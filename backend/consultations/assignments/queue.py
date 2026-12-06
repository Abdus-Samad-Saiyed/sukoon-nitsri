from ..utils import send_priority_queue_prompt
from . import BaseAssignmentHandler


class AssignmentHandler(BaseAssignmentHandler):
    """
    Handler for QUEUE assignment method.
    Assigns consultation to a queue for later assignment by queue managers.
    """

    display_name = "Create followup and assign to queue / group"
    required_fields = ["queue_assignee"]

    def process(self):
        """
        Process request with QUEUE assignment method.
        Creates a consultation assigned to the queue specified in reason.queue_assignee.

        Returns:
            AssignmentResult: Result containing consultation or error
        """

        # Create consultation
        consultation = self._create_consultation()

        # Set queue and remove specific owner
        consultation.group = self.request.reason.queue_assignee
        consultation.owned_by = None  # No specific owner, queue will handle assignment
        consultation.save()

        self.request.consultation = consultation
        self.request.save()

        if not getattr(self.request, "_defer_queue_notify", False):
            self._notify_queue_members(consultation)

    def _notify_queue_members(self, consultation):
        """Push an `incoming request` WebSocket event to every free member of the
        queue so practitioners get a ringtone + priority prompt and can pick it up.
        """
        send_priority_queue_prompt(
            consultation,
            reason_name=self.request.reason.name if self.request.reason else "",
            mode="chat",
        )
