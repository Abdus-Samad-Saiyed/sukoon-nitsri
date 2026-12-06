import { Component, OnDestroy, OnInit, computed, inject, signal } from '@angular/core';
import { CommonModule } from '@angular/common';
import { FormsModule } from '@angular/forms';
import {
  IonButton,
  IonContent,
  IonIcon,
  IonInput,
  IonItem,
  IonSpinner,
  IonTextarea,
  NavController,
  ToastController,
} from '@ionic/angular/standalone';
import { Subject, firstValueFrom, takeUntil } from 'rxjs';
import { AuthService } from '../../core/services/auth.service';
import { DoctorService } from '../../core/services/doctor.service';
import { Reason, Slot } from '../../core/models/consultation.model';
import { Doctor } from '../../core/models/doctor.model';
import { AnonymousSessionResponse } from '../../core/models/user.model';
import { AuthBrandingComponent } from '../../shared/components/auth-branding/auth-branding.component';
import { RoleSwitchComponent } from '../../shared/components/role-switch/role-switch.component';
import { PwaInstallPromptComponent } from '../../shared/components/pwa-install-prompt/pwa-install-prompt.component';

type AnonymousMode = 'immediate' | 'schedule';

@Component({
  selector: 'app-anonymous',
  templateUrl: './anonymous.page.html',
  styleUrls: ['./anonymous.page.scss'],
  standalone: true,
  imports: [
    CommonModule,
    FormsModule,
    IonContent,
    IonItem,
    IonInput,
    IonTextarea,
    IonButton,
    IonIcon,
    IonSpinner,
    AuthBrandingComponent,
    RoleSwitchComponent,
    PwaInstallPromptComponent,
  ],
})
export class AnonymousPage implements OnInit, OnDestroy {
  private destroy$ = new Subject<void>();
  private authService = inject(AuthService);
  private doctorService = inject(DoctorService);
  private navCtrl = inject(NavController);
  private toastCtrl = inject(ToastController);

  mode = signal<AnonymousMode>('immediate');
  nickname = '';
  comment = '';

  isLoadingReasons = signal(true);
  isLoadingDoctors = signal(false);
  isLoadingSlots = signal(false);
  isSubmitting = signal(false);
  errorMessage = signal<string | null>(null);

  reasons = signal<Reason[]>([]);
  immediateReasons = computed(() =>
    this.reasons().filter((r) => r.assignment_method === 'queue')
  );
  scheduleReasons = computed(() =>
    this.reasons().filter((r) => r.assignment_method === 'appointment')
  );

  selectedReasonId = signal<number | null>(null);
  doctors = signal<Doctor[]>([]);
  selectedDoctorId = signal<number | null>(null);
  slots = signal<Slot[]>([]);
  selectedSlot = signal<Slot | null>(null);

  existingSessionAvailable = signal(false);
  sessionCreated = signal<AnonymousSessionResponse | null>(null);
  linkCopied = signal(false);

  ngOnInit(): void {
    void this.initPage();
  }

  private async initPage(): Promise<void> {
    await this.checkExistingAnonymousSession();
    this.loadReasons();
  }

  ngOnDestroy(): void {
    this.destroy$.next();
    this.destroy$.complete();
  }

  private async checkExistingAnonymousSession(): Promise<void> {
    await this.authService.authReady;
    const user = this.authService.currentUserValue;
    if (this.authService.isAuthenticatedValue && user?.temporary) {
      this.existingSessionAvailable.set(true);
    }
  }

  continueExistingSession(): void {
    this.navCtrl.navigateRoot('/home');
  }

  private loadReasons(): void {
    this.isLoadingReasons.set(true);
    this.doctorService
      .getReasons()
      .pipe(takeUntil(this.destroy$))
      .subscribe({
        next: (list) => {
          this.reasons.set(list);
          this.isLoadingReasons.set(false);
          if (!this.immediateReasons().length && this.scheduleReasons().length) {
            this.selectMode('schedule');
          } else {
            const firstImmediate = this.immediateReasons()[0];
            this.selectedReasonId.set(firstImmediate ? firstImmediate.id : null);
          }
        },
        error: () => {
          this.isLoadingReasons.set(false);
        },
      });
  }

  selectMode(nextMode: AnonymousMode): void {
    this.mode.set(nextMode);
    this.errorMessage.set(null);
    this.selectedSlot.set(null);

    if (nextMode === 'immediate') {
      const firstQueue = this.immediateReasons()[0];
      this.selectedReasonId.set(firstQueue ? firstQueue.id : null);
      return;
    }

    const firstSchedule = this.scheduleReasons()[0];
    if (firstSchedule) {
      this.selectScheduleReason(firstSchedule.id);
    }
  }

  selectScheduleReason(reasonId: number): void {
    this.selectedReasonId.set(reasonId);
    this.selectedDoctorId.set(null);
    this.selectedSlot.set(null);
    this.loadDoctorsAndSlots(reasonId);
  }

  onDoctorChange(doctorIdValue: string): void {
    const parsed = doctorIdValue ? Number(doctorIdValue) : null;
    this.selectedDoctorId.set(parsed);
    this.selectedSlot.set(null);
    const reasonId = this.selectedReasonId();
    if (reasonId) {
      this.loadSlots(reasonId, parsed);
    }
  }

  private loadDoctorsAndSlots(reasonId: number): void {
    this.isLoadingDoctors.set(true);
    this.doctorService
      .getDoctorsByReason(reasonId)
      .pipe(takeUntil(this.destroy$))
      .subscribe({
        next: (list) => {
          this.doctors.set(list);
          this.isLoadingDoctors.set(false);
        },
        error: () => {
          this.doctors.set([]);
          this.isLoadingDoctors.set(false);
        },
      });

    this.loadSlots(reasonId, null);
  }

  private loadSlots(reasonId: number, doctorId: number | null): void {
    this.isLoadingSlots.set(true);
    const todayIst = new Date().toISOString().slice(0, 10);
    const params: { from_date: string; user_id?: number } = { from_date: todayIst };
    if (doctorId) {
      params.user_id = doctorId;
    }
    this.doctorService
      .getAvailableSlots(reasonId, params)
      .pipe(takeUntil(this.destroy$))
      .subscribe({
        next: (allSlots) => {
          const now = Date.now();
          const upcoming = allSlots
            .filter((slot) => new Date(`${slot.date}T${slot.start_time}+05:30`).getTime() > now)
            .slice(0, 18);
          this.slots.set(upcoming);
          this.isLoadingSlots.set(false);
        },
        error: () => {
          this.slots.set([]);
          this.isLoadingSlots.set(false);
        },
      });
  }

  selectSlot(slot: Slot): void {
    this.selectedSlot.set(slot);
    this.errorMessage.set(null);
  }

  isSlotSelected(slot: Slot): boolean {
    const current = this.selectedSlot();
    return (
      !!current &&
      current.date === slot.date &&
      current.start_time === slot.start_time &&
      current.user_id === slot.user_id
    );
  }

  formatSlotLabel(slot: Slot): string {
    const dt = new Date(`${slot.date}T${slot.start_time}+05:30`);
    const datePart = dt.toLocaleDateString('en-IN', {
      weekday: 'short',
      day: 'numeric',
      month: 'short',
      timeZone: 'Asia/Kolkata',
    });
    const timePart = dt.toLocaleTimeString('en-IN', {
      hour: '2-digit',
      minute: '2-digit',
      hour12: true,
      timeZone: 'Asia/Kolkata',
    });
    return `${datePart} · ${timePart}`;
  }

  canSubmit(): boolean {
    if (this.isSubmitting()) {
      return false;
    }
    if (this.mode() === 'schedule') {
      return !!this.selectedReasonId() && !!this.selectedSlot();
    }
    return true;
  }

  async startSession(): Promise<void> {
    if (!this.canSubmit()) {
      return;
    }

    this.errorMessage.set(null);
    this.isSubmitting.set(true);

    const payload: {
      nickname?: string;
      reason_id?: number;
      expected_at?: string;
      expected_with_id?: number | null;
      comment?: string;
    } = {};

    const cleanAlias = this.nickname.trim();
    if (cleanAlias) {
      payload.nickname = cleanAlias;
    }
    const cleanComment = this.comment.trim();
    if (cleanComment) {
      payload.comment = cleanComment;
    }

    if (this.mode() === 'schedule') {
      const reasonId = this.selectedReasonId();
      const slot = this.selectedSlot();
      if (!reasonId || !slot) {
        this.isSubmitting.set(false);
        this.errorMessage.set('Please select a session type and time slot.');
        return;
      }
      payload.reason_id = reasonId;
      payload.expected_at = `${slot.date}T${slot.start_time}+05:30`;
      if (this.selectedDoctorId()) {
        payload.expected_with_id = this.selectedDoctorId();
      }
    } else if (this.selectedReasonId()) {
      payload.reason_id = this.selectedReasonId()!;
    }

    try {
      const response = await firstValueFrom(this.authService.startAnonymousSession(payload));
      this.sessionCreated.set(response);
      this.existingSessionAvailable.set(false);
    } catch (err: any) {
      this.errorMessage.set(
        err?.error?.error || err?.error?.detail || 'Could not start anonymous session. Please try again.'
      );
    } finally {
      this.isSubmitting.set(false);
    }
  }

  async copyReturnLink(): Promise<void> {
    const created = this.sessionCreated();
    if (!created?.access_url) {
      return;
    }
    try {
      await navigator.clipboard.writeText(created.access_url);
      this.linkCopied.set(true);
      const toast = await this.toastCtrl.create({
        message: 'Private return link copied to clipboard.',
        duration: 2200,
        position: 'top',
        color: 'success',
      });
      await toast.present();
    } catch {
      const toast = await this.toastCtrl.create({
        message: 'Select and copy the link manually.',
        duration: 2500,
        position: 'top',
        color: 'warning',
      });
      await toast.present();
    }
  }

  enterSession(): void {
    const created = this.sessionCreated();
    if (!created) {
      this.navCtrl.navigateRoot('/home');
      return;
    }
    if (!created.appointment_id && created.consultation_id) {
      this.navCtrl.navigateRoot(['/home'], {
        queryParams: { openChat: created.consultation_id },
      });
    } else {
      this.navCtrl.navigateRoot(['/home'], {
        queryParams: { highlightRequest: created.request_id },
      });
    }
  }

  goToLogin(): void {
    this.navCtrl.navigateRoot('/login');
  }
}
