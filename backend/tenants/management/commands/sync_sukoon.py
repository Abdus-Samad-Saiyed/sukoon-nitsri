"""Idempotent runtime sync for Sukoon @ NITSRI.

Keeps LiveKit server credentials, Constance URLs, email provider, and baseline
counselling data in sync with `.env` after every deployment.
"""

from datetime import time
import os

from constance import config
from django.contrib.auth import get_user_model
from django.core.management.base import BaseCommand, CommandError
from django.db.models import ProtectedError
from django_tenants.utils import schema_context

from consultations.models import (
    Appointment,
    BookingSlot,
    Consultation,
    Queue,
    QueueMembership,
    Reason,
)
from mediaserver.models import Server
from messaging.models import CommunicationMethod, MessagingProvider
from tenants.models import Tenant
from users.models import Organisation, Speciality

User = get_user_model()

LEGACY_MEDICAL_NAMES = {
    "General Medicine",
    "Cardiology",
    "Dermatology",
}

LEGACY_MEDICAL_REASONS = {
    "General consultation",
    "Prescription renewal",
    "Sick leave certificate",
    "Post-surgery follow-up",
    "Cardiac check-up",
    "ECG review",
    "Pre-operative assessment",
    "Skin lesion evaluation",
    "Acne treatment follow-up",
    "Eczema management",
}

LEGACY_CONSULTATION_TITLES = {
    "Post-operative knee follow-up": (
        "Exam stress & study balance",
        "Student experiencing pre-semester exam anxiety and difficulty maintaining a sleep routine.",
    ),
    "Annual cardiac assessment": (
        "Hostel transition & homesickness check-in",
        "First-year student adjusting to hostel life and seeking regular counsellor check-ins.",
    ),
    "Dermatology consultation - suspicious mole": (
        "Placement pressure & burnout support",
        "Final-year student navigating interview stress and burnout.",
    ),
    "Chronic treatment prescription renewal": (
        "Sleep hygiene & focus follow-up",
        "Follow-up conversation on mindfulness techniques and weekly routine.",
    ),
    "Anonymous consultation - referral": (
        "Anonymous support check-in",
        "Confidential support session.",
    ),
    "Seasonal flu follow-up": (
        "Academic workload check-in",
        "Follow-up after mid-semester workload discussion.",
    ),
    "Pre-consultation cardiac surgery": (
        "Personal resilience & coping strategies",
        "Structured support session on managing stress.",
    ),
    "Chronic eczema follow-up": (
        "Mindfulness & relaxation follow-up",
        "Reviewing daily relaxation exercises.",
    ),
}

LEGACY_APPOINTMENT_TITLES = {
    "Wound healing check D+10": "Exam stress follow-up session",
    "Control echocardiography": "Weekly wellness check-in",
    "Mole dermoscopy": "Campus Counselling Room check-in",
    "Prescription renewal teleconsultation": "Sleep & focus check-in",
    "First patient contact": "Initial support check-in",
    "Pre-operative video assessment": "Coping strategies video session",
    "In-office follow-up consultation": "In-person counselling check-in",
    "Flu follow-up teleconsultation": "Academic balance follow-up",
    "Lab results review": "Progress check-in",
}

LEGACY_SAMPLE_PRACTITIONERS = {
    "dr.martin@example.com": {
        "email": "ananya.sharma@nitsri.ac.in",
        "first_name": "Ananya",
        "last_name": "Sharma",
        "job_title": "Campus Counsellor",
    },
    "dr.bernard@example.com": {
        "email": "aarav.mehta@nitsri.ac.in",
        "first_name": "Aarav",
        "last_name": "Mehta",
        "job_title": "Student Wellness Counsellor",
    },
    "dr.duval@example.com": {
        "email": "kavita.kaul@nitsri.ac.in",
        "first_name": "Kavita",
        "last_name": "Kaul",
        "job_title": "Peer Support Coordinator",
    },
}

LEGACY_MEDICAL_JOB_TITLES = {
    "General Practitioner",
    "Cardiologist",
    "Dermatologist",
}

SUKOON_DEFAULT_REASONS = [
    {
        "name": "Call session",
        "duration": 30,
        "assignment_method": "appointment",
        "skip_doctor_selection": False,
        "uses_queue": False,
    },
    {
        "name": "Chat session",
        "duration": 30,
        "assignment_method": "appointment",
        "skip_doctor_selection": False,
        "uses_queue": False,
    },
]


class Command(BaseCommand):
    help = "Sync LiveKit credentials, Constance URLs, email provider, and Sukoon dummy/default data."

    def add_arguments(self, parser):
        parser.add_argument(
            "--schema",
            default=os.getenv("TENANT_SCHEMA", ""),
            help="Tenant schema name (defaults to TENANT_SCHEMA env var or first tenant).",
        )

    def handle(self, *args, **options):
        schema = self._resolve_schema(options["schema"])
        if not schema:
            self.stdout.write(self.style.WARNING("No tenant schema found; skipping sync_sukoon."))
            return

        with schema_context(schema):
            self._sync_livekit()
            self._sync_constance()
            self._sync_email_provider()
            self._cleanup_and_seed_counselling_data()

        self.stdout.write(self.style.SUCCESS(f"Sukoon runtime sync complete for schema '{schema}'."))

    def _resolve_schema(self, requested: str) -> str:
        if requested:
            if requested == "public" or not Tenant.objects.filter(schema_name=requested).exists():
                raise CommandError(f"Tenant schema '{requested}' does not exist or is not a tenant.")
            return requested
        tenant = Tenant.objects.exclude(schema_name="public").order_by("id").first()
        return tenant.schema_name if tenant else ""

    def _sync_livekit(self):
        url = (os.getenv("LIVEKIT_URL") or "").strip()
        api_key = (os.getenv("LIVEKIT_API_KEY") or "").strip()
        api_secret = (os.getenv("LIVEKIT_API_SECRET") or "").strip()

        if not (url and api_key and api_secret):
            self.stdout.write("LIVEKIT_URL/API_KEY/API_SECRET incomplete; skipping LiveKit server sync.")
            return

        server = Server.objects.filter(type="livekit", url=url).first()
        if server is None:
            # Reuse a lone localhost/dev LiveKit row if present so PK/history stays tidy
            existing = list(Server.objects.filter(type="livekit"))
            if len(existing) == 1:
                server = existing[0]
                server.url = url
                server.api_token = api_key
                server.api_secret = api_secret
                server.is_active = True
                server.save()
                self.stdout.write(self.style.SUCCESS(f"Updated LiveKit server -> {url}"))
            else:
                Server.objects.create(
                    url=url,
                    type="livekit",
                    api_token=api_key,
                    api_secret=api_secret,
                    is_active=True,
                )
                self.stdout.write(self.style.SUCCESS(f"Created LiveKit server -> {url}"))
        else:
            server.api_token = api_key
            server.api_secret = api_secret
            server.is_active = True
            server.save(update_fields=["api_token", "api_secret", "is_active"])
            self.stdout.write(f"LiveKit server synced -> {url}")

        if "localhost" not in url and "127.0.0.1" not in url:
            removed, _ = (
                Server.objects.filter(type="livekit")
                .exclude(url=url)
                .filter(url__regex=r"^https?://(localhost|127\.0\.0\.1)")
                .delete()
            )
            if removed:
                self.stdout.write(f"Removed {removed} stale localhost LiveKit entry.")

    def _sync_constance(self):
        tenant_name = (os.getenv("TENANT_NAME") or "Sukoon @ NITSRI").strip()
        primary_domain = (os.getenv("TENANT_PRIMARY_DOMAIN") or "").strip()
        backend_url = (os.getenv("BACKEND_BASE_URL") or "").strip()
        patient_url = (os.getenv("PATIENT_BASE_URL") or "").strip()
        practitioner_url = (os.getenv("PRACTITIONER_BASE_URL") or "").strip()

        if tenant_name and config.site_name in ("HCW@Home", ""):
            config.site_name = tenant_name
        if patient_url:
            config.patient_base_url = patient_url
        if practitioner_url:
            config.practitioner_base_url = practitioner_url
        if backend_url:
            config.backend_base_url = backend_url
        elif primary_domain:
            config.backend_base_url = f"https://{primary_domain}"
        enabled = os.getenv("SUKOON_ANONYMOUS_BOOKING", "true").strip().lower()
        config.anonymous_booking_enabled = enabled in {"1", "true", "yes", "on"}
        if not config.default_phone_region:
            config.default_phone_region = "IN"
        if int(config.temporary_participant_token_expiry_hours or 0) <= 1:
            config.temporary_participant_token_expiry_hours = 24

    def _sync_email_provider(self):
        email_host = (os.getenv("EMAIL_HOST") or "").strip()
        from_email = (
            os.getenv("MESSAGING_FROM_EMAIL")
            or os.getenv("DEFAULT_FROM_EMAIL")
            or os.getenv("EMAIL_HOST_USER")
            or ""
        ).strip()

        if not (email_host and from_email):
            return

        provider, created = MessagingProvider.objects.update_or_create(
            name="email",
            communication_method=CommunicationMethod.email,
            defaults={"from_email": from_email, "is_active": True},
        )
        action = "Created" if created else "Updated"
        self.stdout.write(f"{action} email MessagingProvider ({provider.from_email}).")

    def _cleanup_and_seed_counselling_data(self):
        # Update placeholder upstream organisation name & address if still present
        Organisation.objects.filter(name="HealthBridge International").update(
            name="Sukoon @ NITSRI Counselling Cell",
            street="NIT Srinagar Campus, Hazratbal",
            city="Srinagar",
            postal_code="190006",
            country="India",
        )
        Organisation.objects.filter(street="Rue Gabrielle-Perret-Gentil 4").update(
            street="NIT Srinagar Campus, Hazratbal",
            city="Srinagar",
            postal_code="190006",
            country="India",
        )

        # Normalize upstream sample doctor accounts and medical job titles
        updated_practitioners = 0
        for legacy_email, profile in LEGACY_SAMPLE_PRACTITIONERS.items():
            user = User.objects.filter(email=legacy_email).first()
            if not user:
                continue
            if not User.objects.filter(email=profile["email"]).exists():
                user.email = profile["email"]
            user.first_name = profile["first_name"]
            user.last_name = profile["last_name"]
            user.job_title = profile["job_title"]
            user.timezone = "Asia/Kolkata"
            user.save(
                update_fields=["email", "first_name", "last_name", "job_title", "timezone"]
            )
            updated_practitioners += 1
        updated_practitioners += User.objects.filter(
            job_title__in=LEGACY_MEDICAL_JOB_TITLES
        ).update(job_title="Campus Counsellor")
        if updated_practitioners:
            self.stdout.write(
                f"Normalized {updated_practitioners} legacy practitioner profile(s)."
            )

        # Ensure unified counselling team queue exists and all active counsellors belong to it
        team_queue, _ = Queue.objects.get_or_create(name="NIT Srinagar Counselling Team")
        active_counsellors = User.objects.filter(is_practitioner=True, is_active=True)
        for counsellor in active_counsellors:
            QueueMembership.objects.get_or_create(queue=team_queue, user=counsellor)

        # Consolidate legacy medical queues into the unified counselling team
        legacy_queues = Queue.objects.filter(name__in=LEGACY_MEDICAL_NAMES)
        if legacy_queues.exists():
            Consultation.objects.filter(group__in=legacy_queues).update(group=team_queue)
            Reason.objects.filter(queue_assignee__in=legacy_queues).update(queue_assignee=team_queue)
            for member in QueueMembership.objects.filter(queue__in=legacy_queues).select_related("user"):
                QueueMembership.objects.get_or_create(queue=team_queue, user=member.user)
            legacy_queues.delete()
            self.stdout.write("Consolidated legacy medical queues into NIT Srinagar Counselling Team.")

        # Remove medical specialities and unlink from reasons/users
        Reason.objects.exclude(speciality__isnull=True).update(speciality=None)
        legacy_specs = Speciality.objects.filter(name__in=LEGACY_MEDICAL_NAMES)
        if legacy_specs.exists():
            for spec in legacy_specs:
                spec.user_set.clear()
            deleted_specs, _ = legacy_specs.delete()
            self.stdout.write(f"Removed {deleted_specs} legacy medical speciality records.")

        # Remove legacy medical sample reasons
        deleted_reasons, _ = Reason.objects.filter(name__in=LEGACY_MEDICAL_REASONS).delete()
        if deleted_reasons:
            self.stdout.write(f"Removed {deleted_reasons} legacy medical session reasons.")

        # Replace sample medical consultation/appointment titles from TestData.json
        for old_title, (new_title, new_desc) in LEGACY_CONSULTATION_TITLES.items():
            Consultation.objects.filter(title=old_title).update(
                title=new_title,
                description=new_desc,
            )
        for old_title, new_title in LEGACY_APPOINTMENT_TITLES.items():
            Appointment.objects.filter(title=old_title).update(title=new_title)

        # Ensure only the two simple session types ("Call session", "Chat session") are active.
        canonical_names = [item["name"] for item in SUKOON_DEFAULT_REASONS]
        for item in SUKOON_DEFAULT_REASONS:
            Reason.objects.update_or_create(
                name=item["name"],
                defaults={
                    "duration": item["duration"],
                    "assignment_method": item["assignment_method"],
                    "skip_doctor_selection": item["skip_doctor_selection"],
                    "queue_assignee": team_queue if item["uses_queue"] else None,
                    "speciality": None,
                    "is_active": True,
                },
            )

        deactivated_reasons = 0
        removed_extra_reasons = 0
        for extra_reason in Reason.objects.exclude(name__in=canonical_names):
            try:
                extra_reason.delete()
                removed_extra_reasons += 1
            except ProtectedError:
                if extra_reason.is_active:
                    extra_reason.is_active = False
                    extra_reason.save(update_fields=["is_active"])
                    deactivated_reasons += 1
        if removed_extra_reasons or deactivated_reasons:
            self.stdout.write(
                f"Simplified reasons: removed {removed_extra_reasons}, deactivated {deactivated_reasons}."
            )

        # Ensure at least baseline weekday slots exist if none are configured yet
        if not BookingSlot.objects.exists():
            counsellors = list(
                User.objects.filter(is_practitioner=True, is_active=True, is_superuser=False)
            )
            if not counsellors:
                counsellors = list(User.objects.filter(is_practitioner=True, is_active=True))
            for counsellor in counsellors:
                BookingSlot.objects.create(
                    created_by=counsellor,
                    user=counsellor,
                    start_time=time(9, 30),
                    end_time=time(17, 0),
                    start_break=time(13, 0),
                    end_break=time(14, 0),
                    monday=True,
                    tuesday=True,
                    wednesday=True,
                    thursday=True,
                    friday=True,
                    saturday=False,
                    sunday=False,
                )
            if counsellors:
                self.stdout.write(
                    f"Created default weekday IST availability slots for {len(counsellors)} counsellor(s)."
                )
