from datetime import timedelta
from unittest.mock import patch

from consultations.models import (
    Appointment,
    BookingSlot,
    Consultation,
    Message,
    Participant,
    Queue,
    QueueMembership,
    Reason,
    Request,
)
from constance.test import override_config
from core.authentication import TenantRefreshToken
from django.core.cache import cache
from django.core.management import call_command
from django.test import override_settings
from django.urls import reverse
from django.utils import timezone
from django_tenants.test.cases import TenantTestCase
from django_tenants.test.client import TenantClient
from mediaserver.models import Server
from users.models import User


class AnonymousSessionViewTests(TenantTestCase):
    def setUp(self):
        super().setUp()
        cache.clear()
        self.client = TenantClient(self.tenant)
        self.counsellor = User.objects.create(
            email="counsellor@nitsri.ac.in",
            first_name="Ananya",
            last_name="Sharma",
            is_practitioner=True,
            is_active=True,
        )
        self.counsellor_2 = User.objects.create(
            email="counsellor2@nitsri.ac.in",
            first_name="Aarav",
            last_name="Mehta",
            is_practitioner=True,
            is_active=True,
        )
        self.queue = Queue.objects.create(name="NIT Srinagar Counselling Team")
        QueueMembership.objects.create(queue=self.queue, user=self.counsellor)
        QueueMembership.objects.create(queue=self.queue, user=self.counsellor_2)
        self.chat_reason = Reason.objects.create(
            name="Chat session",
            duration=30,
            assignment_method="appointment",
            skip_doctor_selection=False,
            is_active=True,
        )
        self.call_reason = Reason.objects.create(
            name="Call session",
            duration=30,
            assignment_method="appointment",
            skip_doctor_selection=False,
            is_active=True,
        )
        now_local = timezone.localtime()
        BookingSlot.objects.create(
            created_by=self.counsellor,
            user=self.counsellor,
            start_time=now_local.time().replace(hour=0, minute=0, second=0, microsecond=0),
            end_time=now_local.time().replace(hour=23, minute=59, second=0, microsecond=0),
            start_break=None,
            end_break=None,
            monday=True,
            tuesday=True,
            wednesday=True,
            thursday=True,
            friday=True,
            saturday=True,
            sunday=True,
        )

    def test_anonymous_session_requires_counsellor_and_slot_and_purges_on_close(self):
        url = reverse("anonymous_session")
        # Immediate without counsellor/slot is rejected
        bad_resp = self.client.post(
            url,
            data={"nickname": "CampusGuest", "comment": "Exam stress"},
            content_type="application/json",
        )
        self.assertEqual(bad_resp.status_code, 400)

        slot_iso = (timezone.now() + timedelta(hours=2)).isoformat()
        response = self.client.post(
            url,
            data={
                "nickname": "CampusGuest",
                "comment": "Exam stress",
                "reason_id": self.chat_reason.id,
                "expected_with_id": self.counsellor.id,
                "expected_at": slot_iso,
            },
            content_type="application/json",
        )
        self.assertEqual(response.status_code, 201, response.content)
        payload = response.json()
        self.assertIn("access", payload)
        self.assertIn("refresh", payload)
        self.assertEqual(payload["alias"], "CampusGuest")
        self.assertIsNotNone(payload["consultation_id"])
        self.assertIsNotNone(payload["appointment_id"])

        anon_user = User.objects.get(pk=payload["user_id"])
        self.assertTrue(anon_user.temporary)
        self.assertIsNone(anon_user.email)

        consultation = Consultation.objects.get(pk=payload["consultation_id"])
        self.assertIsNone(consultation.group_id)
        self.assertEqual(consultation.owned_by_id, self.counsellor.id)
        self.assertEqual(consultation.beneficiary_id, anon_user.id)
        self.assertTrue(consultation.visible_by_patient)
        self.assertTrue(consultation.temporary)

        # Student can initiate a call in their booked session
        call_resp = self.client.post(
            f"/api/user/consultations/{consultation.pk}/call/",
            data={},
            content_type="application/json",
            HTTP_AUTHORIZATION=f"Bearer {payload['access']}",
        )
        self.assertEqual(call_resp.status_code, 200, call_resp.content)

        # Counsellor CANNOT initiate outbound calls to student or export anonymous PDF
        c1_token = str(TenantRefreshToken.for_user(self.counsellor).access_token)
        pract_call = self.client.post(
            f"/api/consultations/{consultation.pk}/call/",
            data={},
            content_type="application/json",
            HTTP_AUTHORIZATION=f"Bearer {c1_token}",
        )
        self.assertEqual(pract_call.status_code, 403)

        pdf_resp = self.client.get(
            f"/api/consultations/{consultation.pk}/export/pdf/",
            HTTP_AUTHORIZATION=f"Bearer {c1_token}",
        )
        self.assertEqual(pdf_resp.status_code, 403)

        message = Message.objects.create(
            consultation=consultation,
            created_by=anon_user,
            content="Disposable anonymous chat message",
        )
        # Closing the session erases the chat, booking and temporary account.
        close_resp = self.client.post(
            f"/api/consultations/{consultation.pk}/close/",
            HTTP_AUTHORIZATION=f"Bearer {c1_token}",
        )
        self.assertEqual(close_resp.status_code, 200, close_resp.content)
        self.assertTrue(close_resp.json().get("purged"))
        self.assertFalse(Consultation.objects.filter(pk=payload["consultation_id"]).exists())
        self.assertFalse(Appointment.objects.filter(pk=payload["appointment_id"]).exists())
        self.assertFalse(User.objects.filter(pk=payload["user_id"]).exists())
        self.assertFalse(Message.objects.filter(pk=message.pk).exists())

    def test_booking_lead_time_blocks_current_slot_outside_testing(self):
        soon_iso = (timezone.now() + timedelta(minutes=10)).isoformat()
        with override_settings(TESTING=False), override_config(booking_lead_minutes=30):
            resp = self.client.post(
                reverse("anonymous_session"),
                data={
                    "reason_id": self.call_reason.id,
                    "expected_with_id": self.counsellor.id,
                    "expected_at": soon_iso,
                },
                content_type="application/json",
            )
            self.assertEqual(resp.status_code, 400)
            self.assertIn("30 minutes", resp.json()["error"])

    @override_config(anonymous_booking_enabled=True, public_organisations=False)
    def test_anonymous_booking_discovery_is_scoped(self):
        admin_user = User.objects.create_superuser(email="admin@nitsri.ac.in", password="TestPassword123!")
        BookingSlot.objects.create(
            created_by=admin_user,
            user=admin_user,
            start_time=timezone.localtime().time().replace(hour=0, minute=0, second=0, microsecond=0),
            end_time=timezone.localtime().time().replace(hour=23, minute=59, second=0, microsecond=0),
            monday=True,
            tuesday=True,
            wednesday=True,
            thursday=True,
            friday=True,
            saturday=True,
            sunday=True,
        )
        other = Reason.objects.create(name="Internal intake", assignment_method="appointment")
        self.assertEqual(self.client.get("/api/reasons/").status_code, 401)
        reasons = self.client.get("/api/reasons/?anonymous=1")
        self.assertEqual(reasons.status_code, 200, reasons.content)
        self.assertEqual({r["name"] for r in reasons.json()}, {"Chat session", "Call session"})

        reason_url = f"/api/reasons/{self.chat_reason.pk}"
        doctors = self.client.get(f"{reason_url}/doctors/?anonymous=1")
        self.assertEqual(doctors.status_code, 200, doctors.content)
        self.assertIn({"id": self.counsellor.pk, "first_name": "Ananya", "last_name": "Sharma"}, doctors.json())
        self.assertNotIn(admin_user.pk, [d["id"] for d in doctors.json()])
        self.assertTrue(all(set(doctor) == {"id", "first_name", "last_name"} for doctor in doctors.json()))

        slots = self.client.get(f"{reason_url}/slots/?anonymous=1&user_id={self.counsellor.pk}")
        self.assertEqual(slots.status_code, 200, slots.content)
        self.assertTrue(slots.json())
        self.assertTrue(all("user_email" not in slot for slot in slots.json()))
        admin_slots = self.client.get(f"{reason_url}/slots/?anonymous=1&user_id={admin_user.pk}")
        self.assertEqual(admin_slots.status_code, 200)
        self.assertEqual(admin_slots.json(), [])
        for endpoint in ("doctors", "slots"):
            self.assertEqual(self.client.get(f"/api/reasons/{other.pk}/{endpoint}/?anonymous=1").status_code, 404)

    @override_config(anonymous_booking_enabled=False, public_organisations=False)
    def test_anonymous_booking_discovery_must_be_enabled(self):
        self.assertEqual(self.client.get("/api/reasons/?anonymous=1").status_code, 401)

    @override_config(anonymous_booking_enabled=False, public_organisations=True)
    def test_anonymous_booking_discovery_does_not_leak_via_public_organisations(self):
        self.assertEqual(self.client.get("/api/reasons/?anonymous=1").status_code, 401)
        self.assertEqual(
            self.client.get(f"/api/reasons/{self.chat_reason.pk}/slots/?anonymous=1").status_code,
            401,
        )

    @override_config(campus_booking_only=True)
    def test_signed_in_student_cannot_discover_or_book_extra_reason(self):
        student = User.objects.create(
            email="signed-in-student@nitsri.ac.in",
            is_active=True,
        )
        extra = Reason.objects.create(
            name="Extra test session",
            duration=30,
            assignment_method="appointment",
        )
        token = str(TenantRefreshToken.for_user(student).access_token)
        auth = {"HTTP_AUTHORIZATION": f"Bearer {token}"}
        listed = self.client.get("/api/reasons/", **auth)
        self.assertEqual(listed.status_code, 200)
        self.assertEqual({item["name"] for item in listed.json()}, {"Call session", "Chat session"})
        self.assertEqual(self.client.get(f"/api/reasons/{extra.pk}/slots/", **auth).status_code, 404)
        attempt = self.client.post(
            "/api/requests/",
            data={
                "reason_id": extra.pk,
                "expected_with_id": self.counsellor.pk,
                "expected_at": (timezone.now() + timedelta(hours=2)).isoformat(),
            },
            content_type="application/json",
            **auth,
        )
        self.assertEqual(attempt.status_code, 400)

    def test_anonymous_session_rejects_non_anonymous_reason(self):
        medical_reason = Reason.objects.create(
            name="Prescription renewal",
            duration=15,
            assignment_method="appointment",
            skip_doctor_selection=False,
            is_active=True,
        )
        slot_iso = (timezone.now() + timedelta(hours=2)).isoformat()
        resp = self.client.post(
            reverse("anonymous_session"),
            data={
                "reason_id": medical_reason.id,
                "expected_with_id": self.counsellor.id,
                "expected_at": slot_iso,
            },
            content_type="application/json",
        )
        self.assertEqual(resp.status_code, 400)

    def test_local_sync_deactivates_previous_livekit_after_address_change(self):
        previous = Server.objects.create(
            url="http://192.0.2.1:7880", type="livekit",
            api_token="previous-key", api_secret="previous-secret", is_active=True,
        )
        current_url = "http://192.0.2.2:7880"
        current = Server.objects.create(
            url=current_url, type="livekit",
            api_token="current-key", api_secret="current-secret", is_active=True,
        )
        with patch.dict("os.environ", {
            "LIVEKIT_URL": current_url,
            "LIVEKIT_API_KEY": "current-key",
            "LIVEKIT_API_SECRET": "current-secret",
        }), patch("mediaserver.manager.livekit.Main.test_connection") as check:
            call_command("sync_sukoon", schema=self.tenant.schema_name, single_livekit=True)
        check.assert_called_once()
        self.assertEqual(
            list(Server.objects.filter(type="livekit", is_active=True).values_list("pk", flat=True)),
            [current.pk],
        )
        previous.refresh_from_db()
        self.assertFalse(previous.is_active)

    def test_sync_sukoon_cleans_protected_medical_reasons_and_appointments(self):
        general = Reason.objects.create(
            name="General consultation",
            duration=30,
            assignment_method="queue",
            is_active=True,
        )
        Reason.objects.create(
            name="Book appointment (Cardiology)",
            duration=30,
            assignment_method="appointment",
            is_active=True,
        )
        student = User.objects.create(
            email="student-test@nitsri.ac.in",
            first_name="Student",
            last_name="Test",
            is_practitioner=False,
            is_active=True,
        )
        Request.objects.create(
            created_by=student,
            beneficiary=student,
            reason=general,
        )

        call_command("sync_sukoon", schema=self.tenant.schema_name)

        active_names = set(Reason.objects.filter(is_active=True).values_list("name", flat=True))
        self.assertEqual(active_names, {"Call session", "Chat session"})
        self.assertFalse(Reason.objects.filter(name="Book appointment (Cardiology)").exists())
        general.refresh_from_db()
        self.assertFalse(general.is_active)
        self.assertEqual(general.name, "Archived counselling session")

    def test_scheduled_anonymous_session_rejects_past_slot(self):
        past_iso = (timezone.now() - timedelta(hours=2)).isoformat()
        response = self.client.post(
            reverse("anonymous_session"),
            data={
                "reason_id": self.call_reason.id,
                "expected_with_id": self.counsellor.id,
                "expected_at": past_iso,
            },
            content_type="application/json",
        )
        self.assertEqual(response.status_code, 400)
        self.assertIn("error", response.json())

    def test_stale_auth_cookie_does_not_break_counsellor_login(self):
        self.counsellor.set_password("StrongPass123!")
        self.counsellor.save()
        self.client.cookies["_auth"] = "invalid.stale.jwt.token"
        resp = self.client.post(
            reverse("rest_login"),
            data={
                "email": self.counsellor.email,
                "password": "StrongPass123!",
                "portal": "practitioner",
            },
            content_type="application/json",
        )
        self.assertEqual(resp.status_code, 200, resp.content)
        self.assertIn("access", resp.json())

    def test_sync_sukoon_enables_student_password_login(self):
        student = User.objects.create(
            email="student-pw@nitsri.ac.in",
            first_name="Rohan",
            last_name="Verma",
            is_practitioner=False,
            is_active=True,
        )
        student.set_password("StrongPass123!")
        student.save()

        call_command("sync_sukoon", schema=self.tenant.schema_name)

        config_resp = self.client.get("/api/config/")
        self.assertEqual(config_resp.status_code, 200)
        self.assertTrue(config_resp.json()["enable_patient_password_login"])

        login_resp = self.client.post(
            reverse("rest_login"),
            data={"email": student.email, "password": "StrongPass123!"},
            content_type="application/json",
        )
        self.assertEqual(login_resp.status_code, 200, login_resp.content)
        self.assertIn("access", login_resp.json())

    def test_booked_anonymous_call_appears_on_counsellor_dashboard_and_purges_on_student_close(self):
        slot_iso = (timezone.now() + timedelta(hours=1)).isoformat()
        create_resp = self.client.post(
            reverse("anonymous_session"),
            data={
                "mode": "call",
                "reason_id": self.call_reason.id,
                "expected_with_id": self.counsellor.id,
                "expected_at": slot_iso,
            },
            content_type="application/json",
        )
        self.assertEqual(create_resp.status_code, 201, create_resp.content)
        payload = create_resp.json()
        cid = payload["consultation_id"]
        aid = payload["appointment_id"]
        self.assertIsNotNone(aid)

        c1_token = str(TenantRefreshToken.for_user(self.counsellor).access_token)
        dash_resp = self.client.get(
            "/api/dashboard/",
            HTTP_AUTHORIZATION=f"Bearer {c1_token}",
        )
        self.assertEqual(dash_resp.status_code, 200, dash_resp.content)
        next_appt = dash_resp.json()["next_appointment"]
        self.assertIsNotNone(next_appt)
        self.assertEqual(next_appt["id"], aid)

        # Student ends anonymous session -> purges everything
        close_resp = self.client.post(
            f"/api/user/consultations/{cid}/close/",
            HTTP_AUTHORIZATION=f"Bearer {payload['access']}",
        )
        self.assertEqual(close_resp.status_code, 200, close_resp.content)
        self.assertTrue(close_resp.json().get("purged"))
        self.assertFalse(Consultation.objects.filter(pk=cid).exists())
        self.assertFalse(User.objects.filter(pk=payload["user_id"]).exists())

    def test_app_config_reports_messaging_channel_readiness(self):
        from messaging.models import CommunicationMethod, MessagingProvider

        with override_settings(EMAIL_HOST=""):
            resp = self.client.get("/api/config/")
            self.assertEqual(resp.status_code, 200)
            self.assertFalse(resp.json()["email_configured"])
            self.assertFalse(resp.json()["sms_configured"])

        MessagingProvider.objects.update_or_create(
            name="email",
            communication_method=CommunicationMethod.email,
            defaults={"from_email": "counselling@nitsri.ac.in", "is_active": True},
        )
        with override_settings(EMAIL_HOST="smtp.example.com"):
            resp = self.client.get("/api/config/")
            self.assertEqual(resp.status_code, 200)
            self.assertTrue(resp.json()["email_configured"])

    def test_request_serializer_and_assignment_reject_superuser_counsellor(self):
        from consultations.assignments.appointment import AssignmentHandler

        superuser = User.objects.create_superuser(
            email="admin@nitsri.ac.in",
            password="StrongPass123!",
            is_practitioner=True,
        )
        student = User.objects.create(
            email="student-req@nitsri.ac.in",
            first_name="Asha",
            last_name="Devi",
            is_practitioner=False,
            is_active=True,
        )
        student_token = str(TenantRefreshToken.for_user(student).access_token)
        slot_iso = (timezone.now() + timedelta(hours=2)).isoformat()

        resp = self.client.post(
            reverse("request-list"),
            data={
                "reason_id": self.call_reason.id,
                "expected_with_id": superuser.id,
                "expected_at": slot_iso,
                "type": "online",
            },
            content_type="application/json",
            HTTP_AUTHORIZATION=f"Bearer {student_token}",
        )
        self.assertEqual(resp.status_code, 400, resp.content)

        # Auto-assignment without expected_with must ignore superusers even if only they have slots
        BookingSlot.objects.filter(user=self.counsellor).delete()
        BookingSlot.objects.create(
            created_by=superuser,
            user=superuser,
            start_time="00:00",
            end_time="23:59",
            monday=True,
            tuesday=True,
            wednesday=True,
            thursday=True,
            friday=True,
            saturday=True,
            sunday=True,
        )
        req = Request.objects.create(
            reason=self.call_reason,
            expected_at=timezone.now() + timedelta(hours=2),
            created_by=student,
        )
        self.assertIsNone(AssignmentHandler(req)._find_available_doctor())

    def test_sync_sukoon_seed_demo_creates_counsellors_queue_and_slots(self):
        BookingSlot.objects.all().delete()
        call_command("sync_sukoon", schema=self.tenant.schema_name, seed_demo=True)

        for email in (
            "ananya.sharma@nitsri.ac.in",
            "aarav.mehta@nitsri.ac.in",
            "kavita.kaul@nitsri.ac.in",
        ):
            user = User.objects.get(email=email)
            self.assertTrue(user.is_practitioner)
            self.assertFalse(user.is_superuser)
            self.assertTrue(BookingSlot.objects.filter(user=user).exists())
            self.assertTrue(
                QueueMembership.objects.filter(
                    user=user,
                    queue__name="NIT Srinagar Counselling Team",
                ).exists()
            )

        student = User.objects.get(email="student1@nitsri.ac.in")
        self.assertFalse(student.is_practitioner)
        self.assertTrue(student.is_active)

    def test_webpush_subscribe_is_idempotent_across_relogins_and_users(self):
        student = User.objects.create(
            email="student-push@nitsri.ac.in",
            first_name="Asha",
            last_name="Devi",
            is_practitioner=False,
            is_active=True,
        )
        student_token = str(TenantRefreshToken.for_user(student).access_token)
        counsellor_token = str(TenantRefreshToken.for_user(self.counsellor).access_token)
        payload = {
            "endpoint": "https://push.example.com/sub/shared-browser-endpoint",
            "p256dh": "BTestKeyValue",
            "auth": "TestAuthSecret",
            "browser": "Chrome",
        }

        first = self.client.post(
            reverse("webpush_subscribe"),
            data=payload,
            content_type="application/json",
            HTTP_AUTHORIZATION=f"Bearer {student_token}",
        )
        self.assertEqual(first.status_code, 201, first.content)

        # Switching accounts on the same browser re-uses the same endpoint without 400
        second = self.client.post(
            reverse("webpush_subscribe"),
            data=payload,
            content_type="application/json",
            HTTP_AUTHORIZATION=f"Bearer {counsellor_token}",
        )
        self.assertEqual(second.status_code, 201, second.content)

        # Re-subscribing as the same user also succeeds cleanly
        third = self.client.post(
            reverse("webpush_subscribe"),
            data=payload,
            content_type="application/json",
            HTTP_AUTHORIZATION=f"Bearer {counsellor_token}",
        )
        self.assertEqual(third.status_code, 201, third.content)

    def test_fifo_walkin_queue_order_claim_next_and_busy_guard(self):
        team_queue, _ = Queue.objects.get_or_create(name="NIT Srinagar Counselling Team")
        QueueMembership.objects.get_or_create(queue=team_queue, user=self.counsellor)

        student = User.objects.create(
            email="fifo-student@nitsri.ac.in",
            first_name="Meera",
            last_name="Khan",
            is_practitioner=False,
            is_active=True,
        )
        student_token = str(TenantRefreshToken.for_user(student).access_token)
        counsellor_token = str(TenantRefreshToken.for_user(self.counsellor).access_token)

        # First entry: signed-in student joins FIFO Call Queue
        first_resp = self.client.post(
            reverse("request-list"),
            data={
                "reason_id": self.call_reason.id,
                "scheduling_mode": "queue",
                "mode": "call",
                "comment": "Need quick guidance",
            },
            content_type="application/json",
            HTTP_AUTHORIZATION=f"Bearer {student_token}",
        )
        self.assertEqual(first_resp.status_code, 201, first_resp.content)
        first_cid = first_resp.json()["consultation"]["id"]
        self.assertEqual(first_resp.json()["consultation"]["queue_position"], 1)

        # Second entry: anonymous caller joins FIFO Chat Queue
        second_resp = self.client.post(
            reverse("anonymous_session"),
            data={
                "reason_id": self.chat_reason.id,
                "scheduling_mode": "queue",
                "mode": "chat",
                "nickname": "QuietOwl",
            },
            content_type="application/json",
        )
        self.assertEqual(second_resp.status_code, 201, second_resp.content)
        second_cid = second_resp.json()["consultation_id"]
        self.assertEqual(second_resp.json()["queue_position"], 2)

        future_session = Consultation.objects.create(
            owned_by=self.counsellor,
            created_by=self.counsellor,
            beneficiary=student,
            title="Future booking",
        )
        starts_tomorrow = timezone.now() + timedelta(days=1)
        Appointment.objects.create(
            consultation=future_session,
            created_by=self.counsellor,
            scheduled_at=starts_tomorrow,
            end_expected_at=starts_tomorrow + timedelta(minutes=30),
            status="scheduled",
        )

        # Counsellor dashboard shows waiting queue in strict FIFO order and counsellor free
        dash = self.client.get(
            "/api/dashboard/",
            HTTP_AUTHORIZATION=f"Bearer {counsellor_token}",
        )
        self.assertEqual(dash.status_code, 200, dash.content)
        dash_data = dash.json()
        self.assertTrue(dash_data["is_counsellor_free"])
        self.assertEqual(dash_data["waiting_queue_total"], 2)
        self.assertEqual(
            [item["id"] for item in dash_data["waiting_queue"]],
            [first_cid, second_cid],
        )

        # Claim next picks oldest (first_cid) and creates an online appointment for call mode
        claim_resp = self.client.post(
            reverse("consultation-claim-next"),
            content_type="application/json",
            HTTP_AUTHORIZATION=f"Bearer {counsellor_token}",
        )
        self.assertEqual(claim_resp.status_code, 200, claim_resp.content)
        self.assertEqual(claim_resp.json()["id"], first_cid)
        self.assertEqual(claim_resp.json()["owned_by"]["id"], self.counsellor.id)
        self.assertIsNotNone(claim_resp.json()["next_appointment"])

        # While counsellor has an active open session, claiming another entry is blocked
        busy_claim = self.client.post(
            reverse("consultation-claim-next"),
            content_type="application/json",
            HTTP_AUTHORIZATION=f"Bearer {counsellor_token}",
        )
        self.assertEqual(busy_claim.status_code, 409)

        # Second queued student is now position #1
        dash_after = self.client.get(
            "/api/dashboard/",
            HTTP_AUTHORIZATION=f"Bearer {counsellor_token}",
        ).json()
        self.assertFalse(dash_after["is_counsellor_free"])
        self.assertEqual(dash_after["waiting_queue_total"], 1)
        self.assertEqual(dash_after["waiting_queue"][0]["id"], second_cid)
        self.assertEqual(dash_after["waiting_queue"][0]["queue_position"], 1)
