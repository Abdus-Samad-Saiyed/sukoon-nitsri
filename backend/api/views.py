from datetime import timedelta
import secrets
from zoneinfo import ZoneInfo

from asgiref.sync import async_to_sync
from channels.layers import get_channel_layer
from constance import config
from consultations.assignments import AssignmentManager
from consultations.models import (
    Appointment,
    AppointmentStatus,
    Consultation,
    Participant,
    Queue,
    Reason,
    Request,
    RequestStatus,
    Type,
)
from core.channel_groups import user_group
from django.conf import settings
from django.contrib.contenttypes.models import ContentType
from django.core import signing
from django.db import connection, transaction
from django.db.models import Count
from django.shortcuts import render
from django.utils import timezone
from django.utils.dateparse import parse_datetime
from drf_spectacular.utils import extend_schema
from messaging.models import Message
from rest_framework import status
from rest_framework.permissions import AllowAny
from rest_framework.response import Response
from rest_framework.views import APIView
from core.authentication import TenantRefreshToken
from core.throttling import AnonymousTokenRateThrottle
from users.models import User
from users.services import user_online_service
from users.verification import (
    MAX_VERIFICATION_ATTEMPTS,
    TOKEN_GRACE_PERIOD,
    VERIFICATION_CODE_TTL,
    codes_match,
    read_code_login_token,
)


class IdentityView(APIView):
    """
    Public, unauthenticated endpoint that identifies the backend as a genuine
    HCW instance. Used by native apps to validate a deeplink host before
    trusting it (and before sending any credentials).
    """

    permission_classes = [AllowAny]
    authentication_classes = []

    @extend_schema(
        summary="Backend identity probe",
        description="Returns a known marker proving the host is a HCW backend.",
        responses={
            200: {
                "description": "Identity payload",
                "content": {
                    "application/json": {
                        "example": {
                            "product": "hcw",
                            "product_name": "HCW At Home",
                        }
                    }
                },
            },
        },
    )
    def get(self, request):
        from users.models import Organisation  # local import to avoid cycles

        main_org = Organisation.objects.filter(is_main=True).first()
        return Response(
            {
                "product": "hcw",
                "product_name": "HCW At Home",
                "instance_name": main_org.name if main_org else None,
                # JSON blob signed by Iabsis: {"host","exp","sig"}. Empty if not set.
                "signature": config.instance_signature or None,
            }
        )


class AnonymousTokenAuthView(APIView):
    """
    Authenticate using auth_token and return JWT token.

    ``auth_token`` is either the magic link of an invitation or notification
    (``one_time_auth_token``) or the code login token returned by
    SendVerificationCodeView. A magic link signs its holder in on its own for a
    few minutes after it is minted; past that, and always for a code login
    token, a verification code is sent and must be provided.
    """

    permission_classes = [AllowAny]
    throttle_classes = [AnonymousTokenRateThrottle]

    @extend_schema(
        summary="Anonymous Token Authentication",
        description="Authenticate using auth_token and return JWT token. Within 5 minutes of a magic link being minted, direct access is granted. After that, and always for the token returned by send-verification-code, a verification code is required.",
        request={
            "application/json": {
                "type": "object",
                "properties": {
                    "auth_token": {
                        "type": "string",
                        "description": "Magic link token of the participant, or the token returned by send-verification-code",
                        "example": "550e8400-e29b-41d4-a716-446655440000",
                    },
                    "verification_code": {
                        "type": "string",
                        "description": "6-digit verification code (required if token grace period has expired)",
                        "example": "123456",
                        "minLength": 6,
                        "maxLength": 6,
                    },
                },
                "required": ["auth_token"],
            }
        },
        responses={
            200: {
                "description": "Authentication successful",
                "content": {
                    "application/json": {
                        "example": {
                            "access": "<access-jwt-token>",
                            "refresh": "<refresh-jwt-token>",
                            "user_id": 123,
                        }
                    }
                },
            },
            202: {
                "description": "Verification code sent",
                "content": {
                    "application/json": {
                        "example": {
                            "requires_verification": True,
                            "message": "Verification code sent. Please provide verification_code in next request.",
                        }
                    }
                },
            },
            400: {
                "description": "Bad request",
                "content": {
                    "application/json": {
                        "examples": {
                            "missing_token": {
                                "summary": "Missing auth token",
                                "value": {"error": "auth_token is required"},
                            },
                        }
                    }
                },
            },
            401: {
                "description": "Unauthorized",
                "content": {
                    "application/json": {
                        "examples": {
                            "invalid_token": {
                                "summary": "Invalid auth token",
                                "value": {"error": "Invalid auth_token"},
                            },
                            "invalid_code": {
                                "summary": "Invalid verification code",
                                "value": {"error": "Invalid verification_code"},
                            },
                            "expired_code": {
                                "summary": "Expired verification code",
                                "value": {
                                    "error": "Verification code expired. Please request a new code.",
                                    "code": "verification_code_expired",
                                },
                            },
                        }
                    }
                },
            },
            429: {
                "description": "Too many attempts",
                "content": {
                    "application/json": {
                        "example": {
                            "error": "Too many verification attempts. Please request a new code."
                        }
                    }
                },
            },
        },
    )
    def post(self, request):
        auth_token = request.data.get("auth_token")
        verification_code = request.data.get("verification_code")

        if not auth_token:
            return Response(
                {"error": "auth_token is required"}, status=status.HTTP_400_BAD_REQUEST
            )

        try:
            code_login_user = read_code_login_token(auth_token)
        except signing.SignatureExpired:
            return self.code_expired()
        except signing.BadSignature:
            code_login_user = None
        is_magic_link = code_login_user is None

        with transaction.atomic():
            # Locked: concurrent requests would otherwise each mint a code, or
            # all read the same attempt counter and get far more than three
            # tries.
            users = User.objects.select_for_update()
            try:
                if is_magic_link:
                    user = users.get(one_time_auth_token=auth_token)
                else:
                    user = users.get(pk=code_login_user)
            except User.DoesNotExist:
                return Response(
                    {"error": "Invalid auth_token"},
                    status=status.HTTP_401_UNAUTHORIZED,
                )

            now = timezone.now()

            # Narrower than the "no email" test used before: an account
            # reachable by SMS now goes through the code flow, which is what
            # makes phone-only sign-up as safe as the email one.
            if is_magic_link and user.authenticates_without_code:
                # For temporary users without contact info, use longer expiry period
                token_expiry = timedelta(hours=config.temporary_participant_token_expiry_hours)
                token_valid = (
                    user.verification_code_created_at
                    and (now - user.verification_code_created_at) < token_expiry
                )

                if not token_valid:
                    return Response(
                        {"error": "Token expired. Please request a new access link."},
                        status=status.HTTP_401_UNAUTHORIZED,
                    )

                # Token is valid, authenticate directly
                user.verification_code_created_at = now
                user.save(update_fields=["verification_code_created_at"])
            elif is_magic_link and self.within_grace_period(user, now):
                user.verification_code_created_at = now
                user.save(update_fields=["verification_code_created_at"])
            else:
                rejection = self.check_code(user, verification_code, now, is_magic_link)
                if rejection is not None:
                    return rejection

            refresh = TenantRefreshToken.for_user(user)

        return Response(
            {
                "access": str(refresh.access_token),
                "refresh": str(refresh),
                "user_id": user.id,
                "tenant_id": refresh['tenant_id'],
            },
            status=status.HTTP_200_OK,
        )

    @staticmethod
    def within_grace_period(user, now):
        """Whether the magic link alone signs its holder in right now.

        The window opens when the link is minted, so a link just delivered by
        message works on the first tap, and again once it has been confirmed
        with a code. Any code issued since closes it: a pending one, and just
        as much one burnt by wrong guesses. Otherwise wrong guesses would be a
        way to get rid of the code and fall back on the link alone.
        """
        anchor = user.verification_code_created_at
        if user.verification_code is not None or not anchor:
            return False
        issued_at = user.verification_code_issued_at
        if issued_at is not None and issued_at >= anchor:
            return False
        return now - anchor < TOKEN_GRACE_PERIOD

    def check_code(self, user, verification_code, now, is_magic_link):
        """Send the code or check it; return the answer unless it signs in."""
        if not verification_code:
            # The same code goes out again while it is fresh, and nothing at
            # all within the resend delay: a reloaded page or a second tab must
            # not invalidate the code the person is about to type.
            if user.issue_verification_code(keep_auth_token=True):
                Message.objects.create(
                    sent_to=user,
                    template_system_name="your_authentication_code",
                    content_type=ContentType.objects.get_for_model(user),
                    object_id=user.pk,
                )
            return Response(
                {
                    "requires_verification": True,
                    "message": "Verification code sent. Please provide verification_code in next request.",
                },
                status=status.HTTP_202_ACCEPTED,
            )

        if user.verification_attempts >= MAX_VERIFICATION_ATTEMPTS:
            user.verification_code = None
            user.received_messages.filter(
                template_system_name="your_authentication_code"
            ).delete()
            user.verification_attempts = 0
            user.save(update_fields=["verification_code", "verification_attempts"])
            return Response(
                {"error": "Too many verification attempts. Please request a new code."},
                status=status.HTTP_429_TOO_MANY_REQUESTS,
            )

        if (
            user.verification_code is None
            or not user.verification_code_issued_at
            or now - user.verification_code_issued_at > VERIFICATION_CODE_TTL
        ):
            return self.code_expired()

        if not codes_match(user.verification_code, verification_code):
            user.verification_attempts += 1
            user.save(update_fields=["verification_attempts"])
            return Response(
                {"error": "Invalid verification_code"},
                status=status.HTTP_401_UNAUTHORIZED,
            )

        user.verification_code = None
        user.received_messages.filter(
            template_system_name="your_authentication_code"
        ).delete()
        user.verification_attempts = 0
        update_fields = ["verification_code", "verification_attempts"]
        # A magic link just confirmed with its code works on its own for a few
        # minutes. Not after a code login token: that one went to whoever typed
        # the address, and confirming it says nothing about the link.
        if is_magic_link:
            user.verification_code_created_at = now
            update_fields.append("verification_code_created_at")
        user.save(update_fields=update_fields)
        return None

    @staticmethod
    def code_expired():
        """Distinct from a wrong code, so the apps can say a new one is needed."""
        return Response(
            {
                "error": "Verification code expired. Please request a new code.",
                "code": "verification_code_expired",
            },
            status=status.HTTP_401_UNAUTHORIZED,
        )


class AnonymousSessionView(APIView):
    """Create a temporary identity-free student session and connect directly to a practitioner.

    Supports immediate Chat sessions and immediate or scheduled Call sessions
    without requiring email, phone number, or pre-session forms.
    """

    permission_classes = [AllowAny]
    authentication_classes = []
    throttle_classes = [AnonymousTokenRateThrottle]

    @extend_schema(
        summary="Start Anonymous Counselling Session",
        description=(
            "Create a temporary account without email or phone, connect directly "
            "to an available practitioner for a Chat or Call session, and return "
            "JWT tokens plus session/appointment identifiers."
        ),
        request={
            "application/json": {
                "type": "object",
                "properties": {
                    "mode": {"type": "string", "enum": ["chat", "call"]},
                    "nickname": {"type": "string", "maxLength": 40},
                    "reason_id": {"type": "integer"},
                    "expected_at": {"type": "string", "format": "date-time"},
                    "expected_with_id": {"type": "integer", "nullable": True},
                    "comment": {"type": "string", "maxLength": 2000},
                },
            }
        },
        responses={
            201: {
                "description": "Anonymous session created",
                "content": {
                    "application/json": {
                        "example": {
                            "access": "<jwt-access>",
                            "refresh": "<jwt-refresh>",
                            "user_id": 42,
                            "alias": "Anonymous #A4F2",
                            "access_url": "https://sukoon.campus-nexus.online/student/?auth=...",
                            "request_id": 15,
                            "consultation_id": 12,
                            "appointment_id": None,
                        }
                    }
                },
            }
        },
    )
    def post(self, request):
        data = request.data if isinstance(request.data, dict) else {}

        raw_nickname = str(data.get("nickname") or "").strip()
        if len(raw_nickname) > 40:
            raw_nickname = raw_nickname[:40].strip()
        display_name = raw_nickname or f"Anonymous #{secrets.token_hex(2).upper()}"

        comment = str(data.get("comment") or "").strip()
        if len(comment) > 2000:
            comment = comment[:2000]

        mode = str(data.get("mode") or "").strip().lower()
        reason = self._resolve_reason(data.get("reason_id"), mode=mode)
        if reason is None:
            return Response(
                {"error": "No anonymous counselling session type is available right now."},
                status=status.HTTP_400_BAD_REQUEST,
            )

        expected_at = None
        expected_with = None
        raw_expected_at = data.get("expected_at")
        if reason.assignment_method == "appointment" and raw_expected_at not in (None, ""):
            expected_at, dt_error = self._parse_expected_at(raw_expected_at)
            if dt_error:
                return Response({"error": dt_error}, status=status.HTTP_400_BAD_REQUEST)

        raw_doctor_id = data.get("expected_with_id")
        if raw_doctor_id is not None and raw_doctor_id != "":
            try:
                expected_with = User.objects.get(
                    pk=int(raw_doctor_id), is_practitioner=True, is_active=True
                )
            except (ValueError, TypeError, User.DoesNotExist):
                return Response(
                    {"error": "Selected counsellor is not available."},
                    status=status.HTTP_400_BAD_REQUEST,
                )

        counsellor = self._pick_direct_practitioner(expected_with=expected_with)
        team_queue, _ = Queue.objects.get_or_create(name="NIT Srinagar Counselling Team")
        is_immediate_call = (
            reason.assignment_method == "appointment" and expected_at is None
        )
        if is_immediate_call and counsellor is None:
            return Response(
                {"error": "No counsellor is currently available."},
                status=status.HTTP_400_BAD_REQUEST,
            )

        with transaction.atomic():
            anon_user = User(
                first_name=display_name,
                last_name="",
                email=None,
                mobile_phone_number=None,
                communication_method="manual",
                temporary=True,
                is_first_login=False,
                is_active=True,
                is_practitioner=False,
                timezone=settings.TIME_ZONE or "Asia/Kolkata",
            )
            anon_user.set_unusable_password()
            anon_user.save()

            now = timezone.now()
            if is_immediate_call:
                consultation = Consultation.objects.create(
                    title=f"Anonymous Session — {reason.name}",
                    description=comment or None,
                    beneficiary=anon_user,
                    created_by=counsellor,
                    owned_by=counsellor,
                    group=team_queue,
                    visible_by_patient=True,
                    temporary=False,
                )
                duration = int(reason.duration or 30)
                appointment = Appointment.objects.create(
                    type=Type.online,
                    status=AppointmentStatus.scheduled,
                    consultation=consultation,
                    title=reason.name,
                    scheduled_at=now,
                    end_expected_at=now + timedelta(minutes=duration),
                    created_by=counsellor,
                )
                Participant.objects.create(
                    appointment=appointment,
                    user=anon_user,
                    is_active=True,
                    is_confirmed=True,
                    is_invited=False,
                )
                if counsellor and counsellor.pk != anon_user.pk:
                    Participant.objects.create(
                        appointment=appointment,
                        user=counsellor,
                        is_active=True,
                        is_confirmed=True,
                        is_invited=False,
                    )
                req = Request(
                    created_by=anon_user,
                    beneficiary=anon_user,
                    reason=reason,
                    expected_at=now,
                    expected_with=counsellor,
                    type=Type.online,
                    comment=comment or None,
                    status=RequestStatus.accepted,
                    consultation=consultation,
                    appointment=appointment,
                )
                req._skip_async_assignment = True
                req.save()

                if counsellor:
                    transaction.on_commit(
                        lambda c_id=consultation.pk, p_id=counsellor.pk, u_id=anon_user.pk, q_name=team_queue.name, r_name=reason.name, alias=display_name: self._notify_practitioner_direct(
                            p_id, c_id, u_id, alias, q_name, r_name
                        )
                    )
            else:
                req = Request(
                    created_by=anon_user,
                    beneficiary=anon_user,
                    reason=reason,
                    expected_at=expected_at,
                    expected_with=expected_with or counsellor,
                    type=Type.online,
                    comment=comment or None,
                    status=RequestStatus.requested,
                )
                req._skip_async_assignment = True
                req.save()

                with AssignmentManager(req) as assignment:
                    assignment.handler.process()

                if req.status != RequestStatus.accepted or not req.consultation_id:
                    transaction.set_rollback(True)
                    return Response(
                        {"error": req.refused_reason or "Could not create anonymous session."},
                        status=status.HTTP_400_BAD_REQUEST,
                    )

                consultation = req.consultation
                consultation.title = f"Anonymous Session — {reason.name}"
                consultation.visible_by_patient = True
                consultation.temporary = False
                if consultation.owned_by_id is None and counsellor is not None:
                    consultation.owned_by = counsellor
                if consultation.group_id is None and team_queue is not None:
                    consultation.group = team_queue
                consultation.save(
                    update_fields=[
                        "title",
                        "visible_by_patient",
                        "temporary",
                        "owned_by",
                        "group",
                    ]
                )

            refresh = TenantRefreshToken.for_user(anon_user)

        token_expiry_hours = int(config.temporary_participant_token_expiry_hours or 24)
        issued_at = anon_user.verification_code_created_at or timezone.now()
        expires_at = issued_at + timedelta(hours=token_expiry_hours)
        base_url = (config.patient_base_url or "").rstrip("/")
        access_url = (
            f"{base_url}/?auth={anon_user.one_time_auth_token}"
            if base_url
            else f"/student/?auth={anon_user.one_time_auth_token}"
        )

        return Response(
            {
                "access": str(refresh.access_token),
                "refresh": str(refresh),
                "user_id": anon_user.id,
                "tenant_id": refresh["tenant_id"],
                "alias": display_name,
                "auth_token": anon_user.one_time_auth_token,
                "access_url": access_url,
                "expires_at": expires_at.isoformat(),
                "request_id": req.id,
                "consultation_id": req.consultation_id,
                "appointment_id": req.appointment_id,
            },
            status=status.HTTP_201_CREATED,
        )

    @staticmethod
    def _pick_direct_practitioner(expected_with=None):
        if expected_with is not None:
            return expected_with
        candidates = list(
            User.objects.filter(
                is_practitioner=True, is_active=True, is_superuser=False
            ).order_by("id")
        )
        if not candidates:
            candidates = list(
                User.objects.filter(is_practitioner=True, is_active=True).order_by("id")
            )
        if not candidates:
            return None

        candidate_ids = [c.pk for c in candidates]
        load_rows = (
            Consultation.objects.filter(
                closed_at__isnull=True, owned_by_id__in=candidate_ids
            )
            .values("owned_by_id")
            .annotate(total=Count("id"))
        )
        loads = {row["owned_by_id"]: row["total"] for row in load_rows}
        schema_name = getattr(connection, "schema_name", None)

        def sort_key(user_obj):
            try:
                online = bool(user_online_service.is_user_online(user_obj.pk, schema_name))
            except Exception:
                online = False
            return (0 if online else 1, loads.get(user_obj.pk, 0), user_obj.pk)

        return min(candidates, key=sort_key)

    @staticmethod
    def _notify_practitioner_direct(
        practitioner_id,
        consultation_id,
        user_id,
        alias,
        queue_name,
        reason_name,
    ):
        try:
            channel_layer = get_channel_layer()
            if not channel_layer:
                return
            async_to_sync(channel_layer.group_send)(
                user_group(practitioner_id),
                {
                    "type": "consultation",
                    "consultation_id": consultation_id,
                    "state": "request_assigned",
                    "data": {
                        "user_id": user_id,
                        "user_name": alias,
                        "queue_name": queue_name or "",
                        "reason_name": reason_name or "",
                    },
                },
            )
        except Exception:
            pass

    @staticmethod
    def _resolve_reason(reason_id, mode=""):
        team_queue, _ = Queue.objects.get_or_create(name="NIT Srinagar Counselling Team")
        if reason_id not in (None, ""):
            try:
                reason = Reason.objects.get(pk=int(reason_id), is_active=True)
                if reason.assignment_method == "queue" and reason.queue_assignee_id is None:
                    reason.queue_assignee = team_queue
                    reason.save(update_fields=["queue_assignee"])
                return reason
            except (ValueError, TypeError, Reason.DoesNotExist):
                return None

        if mode == "call":
            call_reason = (
                Reason.objects.filter(is_active=True, assignment_method="appointment")
                .order_by("id")
                .first()
            )
            if call_reason:
                return call_reason
            return Reason.objects.create(
                name="Call session",
                duration=30,
                assignment_method="appointment",
                skip_doctor_selection=False,
                queue_assignee=None,
                speciality=None,
                is_active=True,
            )

        queue_reason = (
            Reason.objects.filter(is_active=True, assignment_method="queue")
            .order_by("id")
            .first()
        )
        if queue_reason:
            if queue_reason.queue_assignee_id is None:
                queue_reason.queue_assignee = team_queue
                queue_reason.save(update_fields=["queue_assignee"])
            return queue_reason

        return Reason.objects.create(
            name="Chat session",
            duration=30,
            assignment_method="queue",
            skip_doctor_selection=True,
            queue_assignee=team_queue,
            speciality=None,
            is_active=True,
        )

    @staticmethod
    def _parse_expected_at(raw_value):
        if not raw_value:
            return None, "Please pick an available time slot."
        dt_value = parse_datetime(str(raw_value))
        if dt_value is None:
            return None, "Invalid date/time format for expected_at."

        ist_tz = ZoneInfo("Asia/Kolkata")
        if timezone.is_naive(dt_value):
            aware_dt = dt_value.replace(tzinfo=ist_tz)
        else:
            aware_dt = dt_value.astimezone(ist_tz)

        if aware_dt <= timezone.now():
            return None, "Cannot book a time slot in the past."
        return aware_dt, None
