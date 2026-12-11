import { Injectable } from '@angular/core';
import { Router } from '@angular/router';
import { RoutePaths } from '../constants/routes';
import { ActiveCallService } from './active-call.service';
import { ToasterService } from './toaster.service';
import { TranslationService } from './translation.service';
import { UserService } from './user.service';
import { ConsultationService } from './consultation.service';
import { getErrorMessage } from '../utils/error-helper';

export interface IncomingCallData {
  callerName: string;
  callerPicture?: string;
  appointmentId: number;
  consultationId: number;
}

export interface RequestAssignedData {
  requesterName: string;
  consultationId: number;
  queueName: string;
  reasonName: string;
  priority?: boolean;
  isAnonymous?: boolean;
  mode?: 'chat' | 'call';
  appointmentId?: number | null;
}

const INCOMING_CALL_TOAST_ID = 'incoming-call';
const REQUEST_ASSIGNED_TOAST_ID = 'request-assigned';

@Injectable({
  providedIn: 'root',
})
export class IncomingCallService {
  private timeoutId: ReturnType<typeof setTimeout> | null = null;
  private audioElement: HTMLAudioElement | null = null;
  private activeCallAppointmentId: number | null = null;
  private currentCallData: IncomingCallData | null = null;
  private currentNotification: Notification | null = null;

  constructor(
    private router: Router,
    private activeCallService: ActiveCallService,
    private toasterService: ToasterService,
    private t: TranslationService,
    private userService: UserService,
    private consultationService: ConsultationService,
  ) {
    this.requestNotificationPermission();
  }

  private async requestNotificationPermission(): Promise<void> {
    if ('Notification' in window && Notification.permission === 'default') {
      await Notification.requestPermission();
    }
  }

  showIncomingCall(data: IncomingCallData): void {
    if (this.currentCallData) {
      return;
    }

    if (this.activeCallAppointmentId === data.appointmentId) {
      return;
    }

    this.currentCallData = data;
    this.playRingtone();
    this.startTimeout();

    this.toasterService.show('neutral', `${data.callerName}`, this.t.instant('incomingCall.isCalling'), {
      id: INCOMING_CALL_TOAST_ID,
      delay: -1,
      closable: false,
      icon: 'phone',
      actions: [
        { label: this.t.instant('incomingCall.accept'), callback: () => this.acceptCall() },
        { label: this.t.instant('incomingCall.decline'), callback: () => this.dismissIncomingCall() },
      ],
    });
    this.showSystemNotification(data);
  }

  private createSystemNotification(title: string, options: NotificationOptions): Notification | undefined {
    if (!('Notification' in window) || Notification.permission !== 'granted') {
      return undefined;
    }
    try {
      return new Notification(title, options);
    } catch {
      // Mobile browsers can reject page notifications after granting permission.
      return undefined;
    }
  }

  private showSystemNotification(data: IncomingCallData): void {
    const title = this.t.instant('incomingCall.isCalling');
    const body = data.callerName;

    const notification = this.createSystemNotification(title, {
      body,
      icon: 'images/logo.svg',
      badge: 'images/logo.svg',
      tag: 'incoming-call',
      requireInteraction: true,
      silent: false,
    });
    if (!notification) return;

    this.currentNotification = notification;
    notification.onclick = () => {
      window.focus();
      this.currentNotification?.close();
    };
  }

  dismissIncomingCall(): void {
    this.stopRingtone();
    this.clearTimeout();
    this.currentCallData = null;
    this.toasterService.dismiss(INCOMING_CALL_TOAST_ID);
    this.closeSystemNotification();
  }

  private closeSystemNotification(): void {
    if (this.currentNotification) {
      this.currentNotification.close();
      this.currentNotification = null;
    }
  }

  acceptCall(): void {
    const callData = this.currentCallData;
    if (!callData) {
      return;
    }

    this.stopRingtone();
    this.clearTimeout();
    this.currentCallData = null;
    this.toasterService.dismiss(INCOMING_CALL_TOAST_ID);
    this.closeSystemNotification();

    this.activeCallService.startCall({
      appointmentId: callData.appointmentId,
      consultationId: callData.consultationId,
    });
    this.setActiveCall(callData.appointmentId);
  }

  setActiveCall(appointmentId: number): void {
    this.activeCallAppointmentId = appointmentId;
  }

  clearActiveCall(): void {
    this.activeCallAppointmentId = null;
  }

  private playRingtone(): void {
    try {
      this.audioElement = new Audio(new URL('audio/ringtone.mp3', document.baseURI).href);
      this.audioElement.loop = false;
      this.audioElement.play().catch(() => undefined);
    } catch {
      // The incoming call prompt still works if ringtone playback is unavailable.
    }
  }

  private stopRingtone(): void {
    if (this.audioElement) {
      this.audioElement.pause();
      this.audioElement.currentTime = 0;
      this.audioElement = null;
    }
  }

  private startTimeout(): void {
    this.clearTimeout();
    this.timeoutId = setTimeout(() => {
      this.dismissIncomingCall();
    }, 45000);
  }

  private clearTimeout(): void {
    if (this.timeoutId) {
      clearTimeout(this.timeoutId);
      this.timeoutId = null;
    }
  }

  showRequestAssigned(data: RequestAssignedData): void {
    this.playRingtone();

    const isPriority = !!(data.priority || data.isAnonymous);
    const subtitle = data.reasonName
      ? `${data.queueName} — ${data.reasonName}`
      : data.queueName;
    const badge = isPriority
      ? data.mode === 'call'
        ? 'PRIORITY · ANONYMOUS CALL'
        : 'PRIORITY · ANONYMOUS CHAT'
      : undefined;

    const isCallRequest = data.mode === 'call' || !!data.appointmentId;
    const acceptLabel = isCallRequest
      ? this.t.instant('incomingCall.acceptAndJoin')
      : this.t.instant('incomingCall.takeOver');

    this.toasterService.show(
      isPriority ? 'warning' : 'neutral',
      this.t.instant('incomingCall.requestAssigned', { name: data.requesterName }),
      subtitle,
      {
        id: `${REQUEST_ASSIGNED_TOAST_ID}-${data.consultationId}`,
        delay: -1,
        closable: true,
        priority: isPriority,
        badge,
        icon: isPriority ? 'warning' : 'phone',
        actions: [
          {
            label: acceptLabel,
            callback: () =>
              this.takeOverConsultation(data.consultationId, data.appointmentId),
          },
          {
            label: this.t.instant('incomingCall.later'),
            callback: () => this.dismissRequest(data.consultationId),
          },
        ],
      },
    );
    this.showRequestSystemNotification(data);
  }

  dismissRequestToast(consultationId: number): void {
    this.stopRingtone();
    this.toasterService.dismiss(`${REQUEST_ASSIGNED_TOAST_ID}-${consultationId}`);
  }

  private dismissRequest(consultationId: number): void {
    this.dismissRequestToast(consultationId);
  }

  private takeOverConsultation(
    consultationId: number,
    appointmentId?: number | null
  ): void {
    this.stopRingtone();
    this.toasterService.dismiss(`${REQUEST_ASSIGNED_TOAST_ID}-${consultationId}`);

    this.consultationService
      .claimConsultation(consultationId)
      .subscribe({
        next: (claimed) => {
          const targetAppointmentId = appointmentId || claimed.next_appointment?.id;
          if (targetAppointmentId) {
            this.router.navigate(
              [`/${RoutePaths.USER}/${RoutePaths.CONSULTATIONS}`, consultationId],
              { queryParams: { appointmentId: String(targetAppointmentId), join: 'true' } },
            );
            return;
          }
          this.router.navigate([
            `/${RoutePaths.USER}/${RoutePaths.CONSULTATIONS}`,
            consultationId,
          ]);
        },
        error: err => {
          this.toasterService.show(
            'error',
            this.t.instant('incomingCall.takeOverErrorTitle'),
            getErrorMessage(err),
          );
        },
      });
  }

  private showRequestSystemNotification(data: RequestAssignedData): void {
    const title = this.t.instant('incomingCall.requestAssigned', { name: data.requesterName });
    const body = data.reasonName
      ? `${data.queueName} — ${data.reasonName}`
      : data.queueName;

    const notification = this.createSystemNotification(title, {
      body,
      icon: 'images/logo.svg',
      badge: 'images/logo.svg',
      tag: `request-assigned-${data.consultationId}`,
      requireInteraction: false,
      silent: false,
    });
    if (!notification) return;

    notification.onclick = () => {
      window.focus();
      notification.close();
    };
  }
}
