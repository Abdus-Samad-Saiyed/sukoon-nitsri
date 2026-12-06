from datetime import timedelta

from consultations.models import (
    Appointment,
    Consultation,
    Participant,
    Queue,
    QueueMembership,
    Reason,
)
from django.core.cache import cache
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
        self.queue = Queue.objects.create(name="NIT Srinagar Counselling Team")
        QueueMembership.objects.create(queue=self.queue, user=self.counsellor)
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

    def test_start_immediate_anonymous_session_and_reenter(self):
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
        self.assertEqual(consultation.owned_by_id, self.counsellor.id)
        self.assertEqual(consultation.beneficiary_id, anon_user.id)
        self.assertTrue(consultation.visible_by_patient)
        self.assertFalse(consultation.temporary)

        # Student can also start an immediate call inside an existing chat consultation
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
        self.assertTrue(
            Participant.objects.filter(
                appointment=appointment, user=self.counsellor, is_active=True
            ).exists()
        )
        self.assertTrue(
            Participant.objects.filter(
                appointment=appointment, user=anon_user, is_active=True
            ).exists()
        )

        # Re-entry link token logs straight back in without email verification code
        token_resp = self.client.post(
            reverse("anonymous_token_auth"),
            data={"auth_token": payload["auth_token"]},
            content_type="application/json",
        )
        self.assertEqual(token_resp.status_code, 200, token_resp.content)
        self.assertEqual(token_resp.json()["user_id"], anon_user.id)

    def test_start_immediate_call_session_connects_directly_to_practitioner(self):
        response = self.client.post(
            reverse("anonymous_session"),
            data={"mode": "call", "reason_id": self.appt_reason.id},
            content_type="application/json",
        )
        self.assertEqual(response.status_code, 201, response.content)
        payload = response.json()
        self.assertIsNotNone(payload["consultation_id"])
        self.assertIsNotNone(payload["appointment_id"])

        consultation = Consultation.objects.get(pk=payload["consultation_id"])
        self.assertEqual(consultation.owned_by_id, self.counsellor.id)
        appointment = Appointment.objects.get(pk=payload["appointment_id"])
        self.assertEqual(appointment.type, "online")
        self.assertEqual(appointment.status, "scheduled")
        self.assertTrue(
            Participant.objects.filter(
                appointment=appointment, user=self.counsellor, is_active=True
            ).exists()
        )

    def test_scheduled_anonymous_session_rejects_past_slot(self):
        past_iso = (timezone.now() - timedelta(hours=2)).isoformat()
        response = self.client.post(
            reverse("anonymous_session"),
            data={"reason_id": self.appt_reason.id, "expected_at": past_iso},
            content_type="application/json",
        )
        self.assertEqual(response.status_code, 400)
        self.assertIn("error", response.json())
