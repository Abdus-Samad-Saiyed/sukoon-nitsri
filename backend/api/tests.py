from datetime import timedelta

from consultations.models import (
    Appointment,
    BookingSlot,
    Consultation,
    Participant,
    Queue,
    QueueMembership,
    Reason,
)
from constance.test import override_config
from core.authentication import TenantRefreshToken
from django.core.cache import cache
from django.test import override_settings
from django.urls import reverse
from django.utils import timezone
from django_tenants.test.cases import TenantTestCase
from django_tenants.test.client import TenantClient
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
        self.queue_reason = Reason.objects.create(
            name="Chat session",
            duration=30,
            assignment_method="queue",
            skip_doctor_selection=True,
            queue_assignee=self.queue,
            is_active=True,
        )
        self.appt_reason = Reason.objects.create(
            name="Call session",
            duration=30,
            assignment_method="appointment",
            skip_doctor_selection=False,
            is_active=True,
        )

    def test_start_immediate_anonymous_session_queues_and_enforces_single_session_per_counsellor(self):
        url = reverse("anonymous_session")
        response = self.client.post(
            url,
            data={"nickname": "CampusGuest", "comment": "Exam stress"},
            content_type="application/json",
        )
        self.assertEqual(response.status_code, 201, response.content)
        payload = response.json()
        self.assertIn("access", payload)
        self.assertIn("refresh", payload)
        self.assertIn("auth_token", payload)
        self.assertEqual(payload["alias"], "CampusGuest")
        self.assertIsNotNone(payload["consultation_id"])
        self.assertIsNone(payload["appointment_id"])

        anon_user = User.objects.get(pk=payload["user_id"])
        self.assertTrue(anon_user.temporary)
        self.assertIsNone(anon_user.email)
        self.assertEqual(anon_user.communication_method, "manual")

        consultation = Consultation.objects.get(pk=payload["consultation_id"])
        self.assertEqual(consultation.group_id, self.queue.id)
        self.assertIsNone(consultation.owned_by_id)
        self.assertEqual(consultation.beneficiary_id, anon_user.id)
        self.assertTrue(consultation.visible_by_patient)
        self.assertTrue(consultation.temporary)

        # Student can start a call inside the queued chat without silently bypassing queue
        call_resp = self.client.post(
            f"/api/user/consultations/{consultation.pk}/call/",
            data={},
            content_type="application/json",
            HTTP_AUTHORIZATION=f"Bearer {payload['access']}",
        )
        self.assertEqual(call_resp.status_code, 200, call_resp.content)
        call_data = call_resp.json()
        self.assertEqual(call_data["consultation_id"], consultation.pk)
        appointment = Appointment.objects.get(pk=call_data["appointment_id"])
        self.assertEqual(appointment.type, "online")

        # Counsellor 1 claims the queued consultation cleanly -> attaches to open appointment
        c1_token = str(TenantRefreshToken.for_user(self.counsellor).access_token)
        c2_token = str(TenantRefreshToken.for_user(self.counsellor_2).access_token)

        claim_resp = self.client.post(
            f"/api/consultations/{consultation.pk}/claim/",
            HTTP_AUTHORIZATION=f"Bearer {c1_token}",
        )
        self.assertEqual(claim_resp.status_code, 200, claim_resp.content)
        consultation.refresh_from_db()
        self.assertEqual(consultation.owned_by_id, self.counsellor.id)
        self.assertTrue(
            Participant.objects.filter(
                appointment=appointment, user=self.counsellor, is_active=True
            ).exists()
        )

        # Counsellor 2 cannot steal an already-claimed session
        conflict_claim = self.client.post(
            f"/api/consultations/{consultation.pk}/claim/",
            HTTP_AUTHORIZATION=f"Bearer {c2_token}",
        )
        self.assertEqual(conflict_claim.status_code, 409)

        # Create a second anonymous Call session queued for counsellors
        second_resp = self.client.post(
            reverse("anonymous_session"),
            data={"mode": "call", "reason_id": self.appt_reason.id},
            content_type="application/json",
        )
        self.assertEqual(second_resp.status_code, 201, second_resp.content)
        second_payload = second_resp.json()
        second_consult = Consultation.objects.get(pk=second_payload["consultation_id"])
        self.assertIsNone(second_consult.owned_by_id)
        self.assertTrue(second_consult.temporary)

        # Counsellor 1 already has an open active session -> cannot take an overlapping session
        overlap_claim = self.client.post(
            f"/api/consultations/{second_consult.pk}/claim/",
            HTTP_AUTHORIZATION=f"Bearer {c1_token}",
        )
        self.assertEqual(overlap_claim.status_code, 409)

        # Counsellor 2 (free) CAN claim the second queued Call session cleanly
        ok_claim = self.client.post(
            f"/api/consultations/{second_consult.pk}/claim/",
            HTTP_AUTHORIZATION=f"Bearer {c2_token}",
        )
        self.assertEqual(ok_claim.status_code, 200, ok_claim.content)

        # Re-entry link token logs straight back in without email verification code
        token_resp = self.client.post(
            reverse("anonymous_token_auth"),
            data={"auth_token": payload["auth_token"]},
            content_type="application/json",
        )
        self.assertEqual(token_resp.status_code, 200, token_resp.content)
        self.assertEqual(token_resp.json()["user_id"], anon_user.id)

    def test_booking_lead_time_blocks_current_slot_outside_testing(self):
        BookingSlot.objects.create(
            created_by=self.counsellor,
            user=self.counsellor,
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
        soon_iso = (timezone.now() + timedelta(minutes=10)).isoformat()
        with override_settings(TESTING=False), override_config(booking_lead_minutes=30):
            resp = self.client.post(
                reverse("anonymous_session"),
                data={"reason_id": self.appt_reason.id, "expected_at": soon_iso},
                content_type="application/json",
            )
            self.assertEqual(resp.status_code, 400)
            self.assertIn("30 minutes", resp.json()["error"])

    def test_scheduled_anonymous_session_rejects_past_slot(self):
        past_iso = (timezone.now() - timedelta(hours=2)).isoformat()
        response = self.client.post(
            reverse("anonymous_session"),
            data={"reason_id": self.appt_reason.id, "expected_at": past_iso},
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

    def test_unclaimed_anonymous_call_visible_on_dashboard_and_claim_enables_can_join(self):
        create_resp = self.client.post(
            reverse("anonymous_session"),
            data={"mode": "call", "reason_id": self.appt_reason.id},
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
        overdue_ids = [c["id"] for c in dash_resp.json()["overdue_consultations"]]
        self.assertIn(cid, overdue_ids)

        unclaimed_appts_resp = self.client.get(
            f"/api/appointments/?consultation={cid}&future=true",
            HTTP_AUTHORIZATION=f"Bearer {c1_token}",
        )
        self.assertEqual(unclaimed_appts_resp.status_code, 200, unclaimed_appts_resp.content)
        unclaimed_appts = (
            unclaimed_appts_resp.json()["results"]
            if isinstance(unclaimed_appts_resp.json(), dict)
            else unclaimed_appts_resp.json()
        )
        self.assertTrue(any(a["id"] == aid for a in unclaimed_appts))

        claim_resp = self.client.post(
            f"/api/consultations/{cid}/claim/",
            HTTP_AUTHORIZATION=f"Bearer {c1_token}",
        )
        self.assertEqual(claim_resp.status_code, 200, claim_resp.content)

        appts_resp = self.client.get(
            f"/api/appointments/?consultation={cid}&future=true",
            HTTP_AUTHORIZATION=f"Bearer {c1_token}",
        )
        self.assertEqual(appts_resp.status_code, 200, appts_resp.content)
        appts = appts_resp.json()["results"] if isinstance(appts_resp.json(), dict) else appts_resp.json()
        self.assertTrue(any(a["id"] == aid and a["can_join"] is True for a in appts))
