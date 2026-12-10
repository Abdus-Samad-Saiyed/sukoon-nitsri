"""Idempotent runtime sync for Sukoon @ NITSRI.

Keeps LiveKit server credentials, Constance URLs, email provider, and baseline
counselling data in sync with `.env` after every deployment.
"""

from datetime import time
import os

from constance import config
from django.conf import settings
from django.contrib.auth import get_user_model
from django.core.management.base import BaseCommand, CommandError
from django.db import transaction
from django.db.models import ProtectedError, Q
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
    "Book appointment (General)",
    "Book appointment (Cardiology)",
    "Book appointment (Dermatology)",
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
    "Sports injury rehabilitation": (
        "Personal wellbeing check-in",
        "Check-in on stress recovery and daily routine.",
    ),
    "Anxiety and insomnia management": (
        "Anxiety & sleep support",
        "Counselling session on managing anxiety and sleep habits.",
    ),
    "Allergy testing results": (
        "Semester adjustment check-in",
        "Check-in on settling into the semester.",
    ),
    "Vaccination schedule review": (
        "Campus support orientation",
        "Overview of available counselling and peer support options.",
    ),
    "Arrhythmia investigation": (
        "Academic stress follow-up",
        "Follow-up discussion on academic workload and coping strategies.",
    ),
    "Post-COVID respiratory follow-up": (
        "Wellness & recovery check-in",
        "Supportive check-in on rest and daily balance.",
    ),
    "Psoriasis treatment evaluation": (
        "Self-care & routine check-in",
        "Reviewing weekly self-care and stress management habits.",
    ),
    "Consultation for General consultation": (
        "General counselling session",
        "Confidential student counselling session.",
    ),
    "Consultation for Book appointment (Cardiology)": (
        "Scheduled counselling session",
        "Scheduled student counselling session.",
    ),
}

LEGACY_APPOINTMENT_TITLES = {
    "Wound healing check D+10": "Exam stress follow-up session",
    "Control echocardiography": "Weekly wellness check-in",
    "Dermatology photo review": "Counselling follow-up",
    "Mole dermoscopy": "Campus Counselling Room check-in",
    "Prescription renewal teleconsultation": "Sleep & focus check-in",
    "First patient contact": "Initial support check-in",
    "Pre-operative video assessment": "Coping strategies video session",
    "In-office follow-up consultation": "In-person counselling check-in",
    "Flu follow-up teleconsultation": "Academic balance follow-up",
    "Lab results review": "Progress check-in",
    "Back pain teleconsultation": "Wellbeing video check-in",
    "Blood pressure review": "Stress management check-in",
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
    },
    {
        "name": "Chat session",
        "duration": 30,
        "assignment_method": "appointment",
        "skip_doctor_selection": False,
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
        parser.add_argument(
            "--all-tenants",
            action="store_true",
            help="Align counselling data in all tenant schemas. Apply runtime URLs and credentials only to the selected schema.",
        )

        parser.add_argument(
            "--data-only",
            action="store_true",
            help="Align counselling data and student sign-in without changing existing runtime URLs or providers.",
        )
        parser.add_argument(
            "--check-livekit",
            action="store_true",
            help="Verify the configured URL and credentials with the LiveKit room API.",
        )

        parser.add_argument(
            "--single-livekit",
            action="store_true",
            help="Verify the configured local LiveKit server and deactivate other LiveKit endpoints in this tenant.",
        )

        parser.add_argument(
            "--seed-demo",
            action="store_true",
            help="Ensure starter NITSRI campus counsellor and student demo accounts exist when missing.",
        )

    def handle(self, *args, **options):
        if options["data_only"] and (options["check_livekit"] or options["single_livekit"]):
            raise CommandError("LiveKit checks require a runtime sync without --data-only.")
        schema = self._resolve_schema(options["schema"])
        if not schema:
            raise CommandError("No tenant schema found. Run bootstrap_tenant first.")

        seed_demo_env = os.getenv("SUKOON_SEED_DEMO", "").strip().lower() in {
            "1",
            "true",
            "yes",
            "on",
        }
        seed_demo = bool(options["seed_demo"] or seed_demo_env)

        schemas = (
            Tenant.objects.exclude(schema_name="public")
            .order_by("id")
            .values_list("schema_name", flat=True)
            if options["all_tenants"]
            else (schema,)
        )
        for tenant_schema in schemas:
            with schema_context(tenant_schema), transaction.atomic():
                if tenant_schema == schema and not options["data_only"]:
                    self._sync_livekit(
                        check=options["check_livekit"] or options["single_livekit"],
                        single=options["single_livekit"],
                    )
                    self._sync_constance()
                    self._sync_email_provider()
                pw_login_env = os.getenv("SUKOON_PATIENT_PASSWORD_LOGIN", "true").strip().lower()
                config.enable_patient_password_login = pw_login_env in {"1", "true", "yes", "on"}
                config.enable_registration = False
                config.public_organisations = False
                config.campus_booking_only = True
                if seed_demo:
                    self._seed_demo_accounts()
                self._cleanup_and_seed_counselling_data()
            self.stdout.write(
                self.style.SUCCESS(f"Sukoon sync complete for schema '{tenant_schema}'.")
            )

    def _resolve_schema(self, requested: str) -> str:
        if requested:
            if requested == "public" or not Tenant.objects.filter(schema_name=requested).exists():
                raise CommandError(f"Tenant schema '{requested}' does not exist or is not a tenant.")
            return requested
        tenant = Tenant.objects.exclude(schema_name="public").order_by("id").first()
        return tenant.schema_name if tenant else ""

    def _sync_livekit(self, *, check, single):
        url = (os.getenv("LIVEKIT_URL") or "").strip()
        api_key = (os.getenv("LIVEKIT_API_KEY") or "").strip()
        api_secret = (os.getenv("LIVEKIT_API_SECRET") or "").strip()

        if not (url and api_key and api_secret):
            if check or any((url, api_key, api_secret)):
                raise CommandError("Set LIVEKIT_URL, LIVEKIT_API_KEY and LIVEKIT_API_SECRET together.")
            self.stdout.write("LIVEKIT_URL/API_KEY/API_SECRET incomplete; skipping LiveKit server sync.")
            return

        if check:
            candidate = Server(type="livekit", url=url, api_token=api_key, api_secret=api_secret)
            try:
                candidate.instance.test_connection()
            except Exception as error:
                raise CommandError(
                    f"LiveKit room API rejected the connection at {candidate.api_url} ({type(error).__name__})."
                ) from error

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
                server = Server.objects.create(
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

        if single:
            deactivated = (Server.objects.filter(type="livekit", is_active=True)
                           .exclude(pk=server.pk).update(is_active=False))
            if deactivated:
                self.stdout.write(f"Deactivated {deactivated} outdated local LiveKit endpoint(s).")
        elif "localhost" not in url and "127.0.0.1" not in url:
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

        if tenant_name:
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

    def _seed_demo_accounts(self):
        from allauth.account.models import EmailAddress

        demo_password = (os.getenv("SUKOON_DEMO_PASSWORD") or "Test1234").strip() or "Test1234"
        accounts = [
            ("ananya.sharma@nitsri.ac.in", "Ananya", "Sharma", True, "Campus Counsellor"),
            ("aarav.mehta@nitsri.ac.in", "Aarav", "Mehta", True, "Campus Counsellor"),
            ("kavita.kaul@nitsri.ac.in", "Kavita", "Kaul", True, "Campus Counsellor"),
            ("student1@nitsri.ac.in", "Rohan", "Verma", False, ""),
        ]
        created_count = 0
        for email, first_name, last_name, is_practitioner, job_title in accounts:
            user, created = User.objects.get_or_create(
                email=email,
                defaults={
                    "first_name": first_name,
                    "last_name": last_name,
                    "job_title": job_title,
                    "is_practitioner": is_practitioner,
                    "is_active": True,
                    "timezone": "Asia/Kolkata",
                    "communication_method": CommunicationMethod.email,
                },
            )
            if created:
                user.set_password(demo_password)
                user.save()
                created_count += 1
            EmailAddress.objects.get_or_create(
                user=user,
                email=email,
                defaults={"verified": True, "primary": True},
            )
        if created_count:
            self.stdout.write(f"Seeded {created_count} starter Sukoon demo account(s).")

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
        active_counsellors = User.objects.filter(
            is_practitioner=True, is_active=True, is_superuser=False
        )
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

        legacy_specs = Speciality.objects.filter(name__in=LEGACY_MEDICAL_NAMES)
        Reason.objects.filter(speciality__in=legacy_specs).update(speciality=None)
        legacy_specs.delete()

        # Replace sample medical consultation/appointment titles from TestData.json
        for old_title, (new_title, new_desc) in LEGACY_CONSULTATION_TITLES.items():
            Consultation.objects.filter(title=old_title).update(
                title=new_title,
                description=new_desc,
            )
        for old_title, new_title in LEGACY_APPOINTMENT_TITLES.items():
            Appointment.objects.filter(title=old_title).update(title=new_title)

        # Keep one bookable row per session type, preserving historical reason references.
        canonical_ids = []
        for item in SUKOON_DEFAULT_REASONS:
            name = item["name"]
            matching_names = Q(name__iexact=name)
            for language in settings.MODELTRANSLATION_LANGUAGES:
                matching_names |= Q(**{f"name_{language}__iexact": name})
            reason = Reason.objects.filter(matching_names).order_by("pk").first() or Reason()
            reason.name = name
            for language in settings.MODELTRANSLATION_LANGUAGES:
                setattr(reason, f"name_{language}", name)
            reason.duration = item["duration"]
            reason.assignment_method = item["assignment_method"]
            reason.skip_doctor_selection = item["skip_doctor_selection"]
            reason.queue_assignee = None
            reason.user_assignee = None
            reason.speciality = None
            reason.is_active = True
            reason.save()
            canonical_ids.append(reason.pk)

        legacy_names = {name.casefold() for name in LEGACY_MEDICAL_REASONS}
        for extra_reason in Reason.objects.exclude(pk__in=canonical_ids):
            names = [
                extra_reason.name,
                *(getattr(extra_reason, f"name_{lang}") for lang in settings.MODELTRANSLATION_LANGUAGES),
            ]
            if any(name and name.casefold() in legacy_names for name in names):
                try:
                    with transaction.atomic():
                        extra_reason.delete()
                    continue
                except ProtectedError:
                    for language in settings.MODELTRANSLATION_LANGUAGES:
                        setattr(extra_reason, f"name_{language}", "Archived counselling session")
                    extra_reason.name = "Archived counselling session"
                    extra_reason.queue_assignee = None
            extra_reason.is_active = False
            extra_reason.save()

        # Ensure at least baseline weekday slots exist for counsellors if none are configured yet
        if not BookingSlot.objects.filter(user__is_superuser=False).exists():
            counsellors = list(
                User.objects.filter(is_practitioner=True, is_active=True, is_superuser=False)
            )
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
