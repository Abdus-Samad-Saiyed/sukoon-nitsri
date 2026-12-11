import json
from datetime import timedelta

from asgiref.sync import async_to_sync
from channels.layers import get_channel_layer
from constance import config
from core.channel_groups import user_group
from django.conf import settings
from django.db import transaction
from django.db.models import Exists, OuterRef, Q
from django.utils import timezone


def campus_booking_reasons(queryset):
    return queryset.filter(
        Q(name__iexact="Call session") | Q(name__iexact="Chat session"),
        is_active=True,
        assignment_method="appointment",
        skip_doctor_selection=False,
    )


def appointment_active_cutoff():
    """Return the datetime before which an appointment *without an explicit end*
    is considered finished.

    An appointment is "still active" while its scheduled_at is more recent than
    this cutoff: the default appointment duration plus the late-join tolerance.

    Prefer :func:`appointment_active_q` for anything that filters appointments:
    this helper cannot account for ``end_expected_at`` and so cuts a long
    appointment short.
    """
    minutes = (
        int(config.default_appointment_duration_in_minutes)
        + int(config.call_limit_join_minutes)
    )
    return timezone.now() - timedelta(minutes=minutes)


def appointment_active_q(prefix=""):
    """Q matching appointments that are still upcoming or ongoing.

    An appointment stays active until its end plus ``call_limit_join_minutes``
    (the window during which participants can still rejoin). The end is
    ``end_expected_at`` when set, otherwise
    ``scheduled_at + default_appointment_duration_in_minutes`` — the same rule
    the auto-close and outcome-detection tasks apply.

    ``prefix`` is the relation to traverse, e.g. ``appointment_active_q(
    "appointments")`` for a queryset of consultations.
    """
    now = timezone.now()
    join_limit = int(config.call_limit_join_minutes)
    default_duration = int(config.default_appointment_duration_in_minutes)

    end_cutoff = now - timedelta(minutes=join_limit)
    start_cutoff = now - timedelta(minutes=default_duration + join_limit)

    field = f"{prefix}__" if prefix else ""
    return Q(
        **{
            f"{field}end_expected_at__isnull": False,
            f"{field}end_expected_at__gte": end_cutoff,
        }
    ) | Q(
        **{
            f"{field}end_expected_at__isnull": True,
            f"{field}scheduled_at__gte": start_cutoff,
        }
    )


def is_appointment_active(appointment, now=None):
    """Python-side counterpart of :func:`appointment_active_q` for one instance.

    Use it when the appointment is already loaded (serializers, single-object
    checks) so the same rule applies as in the querysets.
    """
    if appointment is None or appointment.scheduled_at is None:
        return False

    now = now or timezone.now()
    join_limit = int(config.call_limit_join_minutes)
    end = appointment.end_expected_at or (
        appointment.scheduled_at
        + timedelta(minutes=int(config.default_appointment_duration_in_minutes))
    )
    return end + timedelta(minutes=join_limit) >= now


def _config_minutes(name):
    """Read a constance delay in minutes, treating anything unusable as zero."""
    try:
        return int(getattr(config, name))
    except (TypeError, ValueError):
        return 0


def is_immediate_appointment(appointment, now=None):
    """Whether ``appointment`` starts too soon to ask anyone to confirm.

    Confirming a presence only means something while there is still time to
    act on the answer. An appointment scheduled inside the window it can
    already be joined in — the default appointment duration — is effectively
    immediate: the answer would come back once the call is over, so the
    invitation carries a join link instead of a presence request. The
    last-reminder delay widens the window when it is the longer of the two,
    since a reminder due before the invitation is even read would not reach
    the participant in time either.
    """
    if appointment is None or appointment.scheduled_at is None:
        return False

    now = now or timezone.now()
    minutes = max(
        _config_minutes("default_appointment_duration_in_minutes"),
        _config_minutes("appointment_last_reminder"),
    )
    return appointment.scheduled_at <= now + timedelta(minutes=minutes)


def roster_access_q(user, prefix="appointments"):
    """Q on Consultation matching the rosters that open it to ``user``.

    ``is_consultation_visible`` decides alone, whoever the participant is: it
    is the box the organiser ticks when adding someone, and a practitioner is
    no exception — unticking it and still handing them the follow-up would make
    the choice a decoration. The box defaults to ticked, so a colleague added
    to an appointment does get the chat unless it is explicitly taken away, and
    the practitioners who carry the case reach it as owner, creator or member
    of its queue rather than through a roster row.

    ``prefix`` is the relation to traverse from the queried model, e.g. the
    default ``"appointments"`` for a Consultation queryset.
    """
    field = f"{prefix}__participant__"
    return Q(
        **{
            f"{field}user": user,
            f"{field}is_active": True,
            f"{field}is_consultation_visible": True,
        }
    )


def roster_participant_q(consultation):
    """Q on Participant matching the roster rows that open ``consultation``.

    Participant-side counterpart of :func:`roster_access_q`, for the code that
    starts from the roster rather than from the consultation (real-time fan-out,
    encryption key allow-list).
    """
    return Q(
        appointment__consultation=consultation,
        is_active=True,
        is_consultation_visible=True,
    )


def consultation_access_q(user):
    """Q on Consultation matching every consultation ``user`` may read.

    The single expression of the access rule: a consultation opens to its
    creator, its owner, its beneficiary, the members of its queue, or the
    rosters of its appointments (see :func:`roster_access_q`). Anything reading
    consultation content — a queryset, a nested serializer, a socket — must
    gate on this and nothing wider.

    ``visible_by_patient`` is what hides a follow-up from the person it
    concerns, so the beneficiary branch carries it. A temporary consultation —
    the chat container spun up for an appointment booked outside any follow-up
    — is no exception: its participants are on a roster like any other, so the
    visibility box decides there too. Whoever booked the appointment owns that
    container and reaches it as its creator.
    """
    return (
        Q(created_by=user)
        | Q(owned_by=user)
        | Q(beneficiary=user, visible_by_patient=True)
        | Q(group__users=user)
        | roster_access_q(user)
    )


def can_access_consultation(user, consultation):
    """Whether ``user`` may read ``consultation``.

    Single-instance counterpart of :func:`consultation_access_q`, for the code
    that already holds the consultation (nested serializers, socket handshakes)
    and cannot express the rule as a queryset filter.
    """
    from .models import Consultation

    if consultation is None or not getattr(user, "is_authenticated", False):
        return False
    return (
        Consultation.objects.filter(pk=consultation.pk)
        .filter(consultation_access_q(user))
        .exists()
    )


# Live transcription sessions flag their call as transcribed in the cache while
# they run, renewing the flag well before it expires. The transcript is posted in
# the chat a while after a session stops, and only once the flag is gone: until
# then another session is still transcribing the call and will post it when it
# stops in turn, and a short pause (captions toggled, microphones muted) does not
# split the transcript into several messages.
TRANSCRIPTION_ACTIVITY_TTL = 15
TRANSCRIPT_POST_DELAY = 60


def transcription_active_key(appointment_pk):
    """Cache key flagging an appointment whose call is being transcribed."""
    return f"transcription_active:{appointment_pk}"


def get_booking_lead_minutes():
    """Minimum lead time (minutes) before a slot starts; 0 during automated tests."""
    if getattr(settings, "TESTING", False):
        return 0
    return max(0, _config_minutes("booking_lead_minutes"))


def practitioner_has_appointment_overlap(
    practitioner_id,
    start_dt,
    end_dt,
    exclude_consultation_id=None,
    fallback_duration_minutes=None,
):
    """Return True if ``practitioner_id`` has a scheduled appointment overlapping [start_dt, end_dt]."""
    from .models import Appointment, AppointmentStatus

    if not practitioner_id:
        return False

    duration = fallback_duration_minutes or max(
        1, _config_minutes("default_appointment_duration_in_minutes") or 30
    )
    qs = Appointment.objects.filter(
        Q(consultation__owned_by_id=practitioner_id)
        | Q(participant__user_id=practitioner_id, participant__is_active=True),
        status=AppointmentStatus.scheduled,
        scheduled_at__lt=end_dt,
    )
    if exclude_consultation_id is not None:
        qs = qs.exclude(consultation_id=exclude_consultation_id)

    fallback_cutoff = start_dt - timedelta(minutes=duration)
    return qs.filter(
        Q(end_expected_at__gt=start_dt)
        | Q(end_expected_at__isnull=True, scheduled_at__gt=fallback_cutoff)
    ).exists()


def practitioner_has_active_session(
    practitioner_id,
    exclude_consultation_id=None,
    now=None,
):
    """Check for an open unscheduled session or an overlapping appointment."""
    from .models import Appointment, Consultation

    if not practitioner_id:
        return False

    now = now or timezone.now()
    open_qs = Consultation.objects.filter(
        owned_by_id=practitioner_id,
        closed_at__isnull=True,
    ).filter(~Exists(Appointment.objects.filter(consultation_id=OuterRef("pk"))))
    if exclude_consultation_id is not None:
        open_qs = open_qs.exclude(pk=exclude_consultation_id)
    if open_qs.exists():
        return True

    duration = max(1, _config_minutes("default_appointment_duration_in_minutes") or 30)
    return practitioner_has_appointment_overlap(
        practitioner_id,
        now,
        now + timedelta(minutes=duration),
        exclude_consultation_id=exclude_consultation_id,
        fallback_duration_minutes=duration,
    )


def send_priority_queue_prompt(
    consultation,
    reason_name="",
    mode="chat",
    is_anonymous=None,
    users=None,
):
    """Notify free queue members with a priority request_assigned WebSocket event."""
    if not consultation or not consultation.group_id:
        return

    try:
        channel_layer = get_channel_layer()
    except Exception:
        return
    if not channel_layer:
        return

    from .models import AppointmentStatus, Type

    anon_flag = bool(consultation.temporary if is_anonymous is None else is_anonymous)
    requester = consultation.beneficiary or consultation.created_by
    requester_name = ""
    if requester:
        requester_name = requester.name or requester.email or ""

    active_online_appt = (
        consultation.appointments.filter(
            status=AppointmentStatus.scheduled,
            type=Type.online,
        )
        .order_by("scheduled_at")
        .first()
    )

    payload = {
        "type": "consultation",
        "consultation_id": consultation.pk,
        "state": "request_assigned",
        "data": {
            "user_id": requester.pk if requester else None,
            "user_name": requester_name,
            "queue_name": consultation.group.name,
            "reason_name": reason_name or "",
            "priority": anon_flag,
            "is_anonymous": anon_flag,
            "mode": mode,
            "appointment_id": active_online_appt.pk if active_online_appt else None,
        },
    }

    recipients = (
        list(users)
        if users is not None
        else list(
            consultation.group.users.filter(is_active=True, is_practitioner=True)
        )
    )
    for member in recipients:
        if practitioner_has_active_session(member.pk, exclude_consultation_id=consultation.pk):
            continue
        try:
            async_to_sync(channel_layer.group_send)(user_group(member.pk), payload)
        except Exception:
            pass


def get_or_create_default_counselling_queue():
    """Return the unified counselling Queue, creating and populating it if needed."""
    from django.contrib.auth import get_user_model
    from .models import Queue, QueueMembership

    queue = (
        Queue.objects.filter(name="NIT Srinagar Counselling Team").first()
        or Queue.objects.order_by("id").first()
    )
    if queue is None:
        queue = Queue.objects.create(name="NIT Srinagar Counselling Team")

    user_model = get_user_model()
    for counsellor in user_model.objects.filter(
        is_practitioner=True, is_active=True, is_superuser=False
    ):
        QueueMembership.objects.get_or_create(queue=queue, user=counsellor)
    return queue


def get_consultation_session_mode(consultation):
    """Return 'call' if the queued/open consultation is for a call, else 'chat'."""
    if not consultation:
        return "chat"
    from .models import AppointmentStatus, Type

    if consultation.appointments.filter(
        type=Type.online,
        status=AppointmentStatus.scheduled,
    ).exists():
        return "call"

    req = getattr(consultation, "request", None)
    reason_name = (req.reason.name if req and req.reason else "") or ""
    title = consultation.title or ""
    if "call" in reason_name.lower() or "call" in title.lower():
        return "call"
    return "chat"


def get_consultation_queue_position(consultation):
    """Return 1-based FIFO queue position for an unclaimed open queued consultation."""
    from .models import Consultation

    if (
        not consultation
        or consultation.closed_at is not None
        or consultation.owned_by_id is not None
        or consultation.group_id is None
    ):
        return None

    earlier = (
        Consultation.objects.filter(
            closed_at__isnull=True,
            owned_by__isnull=True,
            group_id=consultation.group_id,
        )
        .filter(
            Q(created_at__lt=consultation.created_at)
            | Q(created_at=consultation.created_at, id__lt=consultation.pk)
        )
        .count()
    )
    return earlier + 1


def enqueue_walkin_consultation(req, mode=None, is_anonymous=None):
    """Create an unassigned FIFO queue consultation for ``req`` and notify counsellors."""
    from .assignments import AssignmentManager
    from .models import Consultation, RequestStatus

    beneficiary = req.beneficiary or req.created_by
    if is_anonymous is None:
        is_anonymous = bool(beneficiary and getattr(beneficiary, "temporary", False))

    reason_name = req.reason.name if req.reason else "Counselling session"
    if mode not in {"call", "chat"}:
        mode = "call" if "call" in reason_name.lower() else "chat"

    if req.reason and req.reason.queue_assignee_id:
        queue = req.reason.queue_assignee
    else:
        queue = get_or_create_default_counselling_queue()

    prefix = "Anonymous Queue" if is_anonymous else "Walk-in Queue"
    consultation = Consultation.objects.create(
        created_by=req.created_by,
        owned_by=None,
        beneficiary=beneficiary,
        group=queue,
        visible_by_patient=True,
        temporary=bool(is_anonymous),
        title=f"{prefix} — {reason_name}",
        description=req.comment or f"Walk-in FIFO queue ({reason_name})",
    )

    req.consultation = consultation
    req.status = RequestStatus.accepted
    req.save(update_fields=["consultation", "status"])

    try:
        AssignmentManager(req)._provision_consultation_encryption()
    except Exception:
        pass

    consultation_id = consultation.pk
    anon_flag = bool(is_anonymous)
    session_mode = mode

    def _notify_queue():
        queued = (
            Consultation.objects.select_related("group", "beneficiary", "created_by")
            .filter(pk=consultation_id)
            .first()
        )
        if queued:
            send_priority_queue_prompt(
                queued,
                reason_name=reason_name,
                mode=session_mode,
                is_anonymous=anon_flag,
            )

    transaction.on_commit(_notify_queue)
    return consultation


def claim_consultation_for_practitioner(consultation, practitioner):
    """Assign ``consultation`` to ``practitioner``, open a call appointment if needed,
    and notify waiting queue participants and the student."""
    from .models import Appointment, AppointmentStatus, Participant, Type

    consultation.owned_by = practitioner
    consultation.save(update_fields=["owned_by"])

    active_appt = None
    for appt in consultation.appointments.filter(
        status=AppointmentStatus.scheduled,
        type=Type.online,
    ).order_by("scheduled_at"):
        Participant.objects.update_or_create(
            appointment=appt,
            user=practitioner,
            defaults={"is_active": True, "is_confirmed": True, "is_invited": False},
        )
        if active_appt is None:
            active_appt = appt

    mode = get_consultation_session_mode(consultation)
    if active_appt is None and mode == "call":
        now = timezone.now()
        scheduled_at = now + timedelta(seconds=30)
        duration = max(1, _config_minutes("default_appointment_duration_in_minutes") or 30)
        active_appt = Appointment.objects.create(
            consultation=consultation,
            created_by=practitioner,
            scheduled_at=scheduled_at,
            end_expected_at=scheduled_at + timedelta(minutes=duration),
            type=Type.online,
            status=AppointmentStatus.scheduled,
            title=consultation.title or "Walk-in Call",
        )
        student = consultation.beneficiary or consultation.created_by
        if student and student.pk != practitioner.pk:
            Participant.objects.update_or_create(
                appointment=active_appt,
                user=student,
                defaults={"is_active": True, "is_confirmed": True, "is_invited": True},
            )
        Participant.objects.update_or_create(
            appointment=active_appt,
            user=practitioner,
            defaults={"is_active": True, "is_confirmed": True, "is_invited": True},
        )
        req = getattr(consultation, "request", None)
        if req and not req.appointment_id:
            req.appointment = active_appt
            req.save(update_fields=["appointment"])

    appt_id = active_appt.pk if active_appt else None
    consultation_id = consultation.pk
    practitioner_id = practitioner.pk

    def _on_commit():
        from .models import Consultation

        fresh = (
            Consultation.objects.select_related("group", "beneficiary", "created_by", "owned_by")
            .filter(pk=consultation_id)
            .first()
        )
        if not fresh:
            return
        broadcast_request_claimed(fresh, practitioner_id)
        notify_student_queue_turn_ready(
            fresh,
            practitioner,
            appointment_id=appt_id,
            mode=mode,
        )

    transaction.on_commit(_on_commit)
    return active_appt


def notify_student_queue_turn_ready(consultation, practitioner, appointment_id=None, mode="chat"):
    """Notify the student immediately over WebSocket (and WebPush if configured) that their turn arrived."""
    student_ids = []
    for candidate in (getattr(consultation, "beneficiary", None), getattr(consultation, "created_by", None)):
        if candidate and candidate.pk and candidate.pk not in student_ids:
            student_ids.append(candidate.pk)
    if not student_ids:
        return

    practitioner_name = ""
    if practitioner:
        practitioner_name = (
            getattr(practitioner, "name", None)
            or f"{getattr(practitioner, 'first_name', '')} {getattr(practitioner, 'last_name', '')}".strip()
            or getattr(practitioner, "email", "")
        )

    try:
        channel_layer = get_channel_layer()
    except Exception:
        channel_layer = None

    if channel_layer:
        payload = {
            "type": "consultation",
            "consultation_id": consultation.pk,
            "state": "queue_turn_ready",
            "data": {
                "owned_by_id": practitioner.pk if practitioner else None,
                "owned_by_name": practitioner_name,
                "appointment_id": appointment_id,
                "mode": mode,
            },
        }
        for uid in student_ids:
            try:
                async_to_sync(channel_layer.group_send)(user_group(uid), payload)
                if appointment_id:
                    async_to_sync(channel_layer.group_send)(
                        user_group(uid),
                        {
                            "type": "appointment",
                            "appointment_id": appointment_id,
                            "consultation_id": consultation.pk,
                            "state": "created",
                        },
                    )
            except Exception:
                pass

    vapid_key = getattr(settings, "WEBPUSH_VAPID_PRIVATE_KEY", None)
    if not vapid_key:
        return

    try:
        from pywebpush import webpush
        from users.models import WebPushSubscription

        subs = WebPushSubscription.objects.filter(user_id__in=student_ids, is_active=True)
        if not subs.exists():
            return
        body = (
            f"{practitioner_name} is ready for your session. Tap to join now."
            if practitioner_name
            else "A counsellor is ready for your session. Tap to join now."
        )
        push_payload = json.dumps(
            {
                "title": "Your counselling turn has arrived",
                "body": body,
                "icon": "/assets/icons/icon-192x192.png",
                "badge": "/assets/icons/icon-72x72.png",
                "data": {
                    "consultation_id": consultation.pk,
                    "appointment_id": appointment_id,
                },
            }
        )
        vapid_claims = {"sub": getattr(settings, "WEBPUSH_VAPID_CLAIMS_EMAIL", "mailto:admin@example.com")}
        for sub in subs:
            try:
                webpush(
                    subscription_info=sub.subscription_info,
                    data=push_payload,
                    vapid_private_key=vapid_key,
                    vapid_claims=vapid_claims,
                )
            except Exception:
                pass
    except Exception:
        pass


def broadcast_request_claimed(consultation, claimed_by_id):
    """Tell queue members (and waiting students in the queue) that a queued consultation has been claimed."""
    if not consultation or not consultation.group_id:
        return

    try:
        channel_layer = get_channel_layer()
    except Exception:
        return
    if not channel_layer:
        return

    from .models import Consultation

    payload = {
        "type": "consultation",
        "consultation_id": consultation.pk,
        "state": "request_claimed",
        "data": {
            "owned_by_id": claimed_by_id,
        },
    }
    recipient_ids = set(
        consultation.group.users.filter(is_active=True, is_practitioner=True).values_list(
            "pk", flat=True
        )
    )
    if getattr(consultation, "beneficiary_id", None):
        recipient_ids.add(consultation.beneficiary_id)
    if getattr(consultation, "created_by_id", None):
        recipient_ids.add(consultation.created_by_id)

    for uid in recipient_ids:
        try:
            async_to_sync(channel_layer.group_send)(user_group(uid), payload)
        except Exception:
            pass

    waiting = Consultation.objects.filter(
        closed_at__isnull=True, owned_by__isnull=True, group_id=consultation.group_id,
    ).values_list("pk", "beneficiary_id", "created_by_id")
    for waiting_id, beneficiary_id, creator_id in waiting:
        for uid in {beneficiary_id, creator_id} - {None}:
            try:
                async_to_sync(channel_layer.group_send)(user_group(uid), {
                    "type": "consultation",
                    "consultation_id": waiting_id,
                    "state": "queue_position_changed",
                })
            except Exception:
                pass


def notify_waiting_queue_on_free(practitioner):
    """When a practitioner closes their active session, prompt them for the next waiting queue session."""
    from .models import AppointmentStatus, Consultation, Type

    if not practitioner or not getattr(practitioner, "is_practitioner", False):
        return
    if practitioner_has_active_session(practitioner.pk):
        return

    waiting = (
        Consultation.objects.filter(
            closed_at__isnull=True,
            owned_by__isnull=True,
            group__users=practitioner,
        )
        .select_related("group", "beneficiary", "created_by")
        .order_by("created_at", "id")
        .first()
    )
    if not waiting:
        return

    has_online_appt = waiting.appointments.filter(
        type=Type.online, status=AppointmentStatus.scheduled
    ).exists()
    send_priority_queue_prompt(
        waiting,
        reason_name=waiting.title or "",
        mode="call" if has_online_appt else "chat",
        is_anonymous=waiting.temporary,
        users=[practitioner],
    )


def is_anonymous_consultation(consultation):
    """Return True when ``consultation`` belongs to a temporary/anonymous user."""
    if not consultation:
        return False
    if getattr(consultation, "temporary", False):
        return True
    beneficiary = getattr(consultation, "beneficiary", None)
    creator = getattr(consultation, "created_by", None)
    return bool(
        (beneficiary and getattr(beneficiary, "temporary", False))
        or (creator and getattr(creator, "temporary", False))
    )


def purge_anonymous_user_data(user=None, consultation=None):
    """Erase all consultations, messages, appointments, requests, and the temporary user.

    Also tears down any pinned LiveKit room before deleting database rows so
    in-progress calls disconnect cleanly and leave no stored logs or history.
    """
    from django.contrib.contenttypes.models import ContentType
    from django.db import transaction
    from messaging.models import Message as NotificationMessage
    from users.models import WebPushSubscription

    from .models import Appointment, Consultation, Participant, Request
    from .signals import _eject_and_release_room

    if user is None and consultation is not None:
        beneficiary = getattr(consultation, "beneficiary", None)
        creator = getattr(consultation, "created_by", None)
        if beneficiary and getattr(beneficiary, "temporary", False):
            user = beneficiary
        elif creator and getattr(creator, "temporary", False):
            user = creator

    if user is not None and not getattr(user, "temporary", False):
        user = None

    with transaction.atomic():
        if user is not None:
            consultations_qs = Consultation.objects.filter(
                Q(beneficiary=user) | Q(created_by=user)
            ).distinct()
        elif consultation is not None and getattr(consultation, "temporary", False):
            consultations_qs = Consultation.objects.filter(pk=consultation.pk)
        else:
            return

        consultation_list = list(consultations_qs.prefetch_related("appointments"))
        consultation_ids = [c.pk for c in consultation_list]
        appointment_ids = []
        for item in consultation_list:
            _eject_and_release_room(item.room_uuid)
            for appt in item.appointments.all():
                appointment_ids.append(appt.pk)
                _eject_and_release_room(appt.room_uuid)

        request_ids = list(
            Request.objects.filter(
                Q(consultation_id__in=consultation_ids)
                | (Q(created_by=user) | Q(beneficiary=user) if user else Q(pk__in=[]))
            ).values_list("pk", flat=True)
        )

        # Delete audit/notification message logs tied to erased objects
        ct_filters = Q()
        if consultation_ids:
            ct_filters |= Q(
                content_type=ContentType.objects.get_for_model(Consultation),
                object_id__in=consultation_ids,
            )
        if appointment_ids:
            ct_filters |= Q(
                content_type=ContentType.objects.get_for_model(Appointment),
                object_id__in=appointment_ids,
            )
        if request_ids:
            ct_filters |= Q(
                content_type=ContentType.objects.get_for_model(Request),
                object_id__in=request_ids,
            )
        if user is not None:
            ct_filters |= Q(
                content_type=ContentType.objects.get_for_model(user),
                object_id=user.pk,
            )
            if user.email:
                ct_filters |= Q(recipient_email=user.email)
        if ct_filters:
            NotificationMessage.objects.filter(ct_filters).delete()

        if consultation_ids:
            Consultation.objects.filter(pk__in=consultation_ids).delete()
        if request_ids:
            Request.objects.filter(pk__in=request_ids).delete()

        if user is not None:
            Participant.objects.filter(user=user).delete()
            WebPushSubscription.objects.filter(user=user).delete()
            user.delete()
