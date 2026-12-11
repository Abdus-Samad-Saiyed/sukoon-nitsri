import { Component, OnInit, OnDestroy, signal, computed, inject } from '@angular/core';
import { CommonModule } from '@angular/common';
import { FormsModule } from '@angular/forms';
import { ActivatedRoute, Router } from '@angular/router';
import {
  IonContent,
  IonButton,
  IonIcon,
  IonCardContent,
  IonSpinner,
  IonTextarea,
  AlertController,
  NavController,
  ToastController,
  ViewWillEnter
} from '@ionic/angular/standalone';
import { TranslatePipe } from '@ngx-translate/core';
import { Subject, firstValueFrom, takeUntil } from 'rxjs';
import { TranslationService } from '../../core/services/translation.service';
import { DoctorService } from '../../core/services/doctor.service';
import { ConsultationService, ConsultationRequestData } from '../../core/services/consultation.service';
import { AuthService } from '../../core/services/auth.service';
import { MediaPermissionService, MediaPermissionState } from '../../core/services/media-permission.service';
import { AuthFormComponent, AuthFormMode } from '../../shared/components/auth-form/auth-form.component';
import { Doctor } from '../../core/models/doctor.model';
import { Reason, Slot, CustomField } from '../../core/models/consultation.model';
import { AppHeaderComponent } from '../../shared/app-header/app-header.component';
import { AppFooterComponent } from '../../shared/app-footer/app-footer.component';

const BOOKING_DRAFT_KEY = 'sukoon_booking_draft';

interface BookingDraft {
  doctor: Doctor | null;
  reason: Reason | null;
  slot: Slot | null;
  schedulingMode?: 'appointment' | 'queue';
  anonymousMode?: boolean;
  customFieldValues: Record<number, string>;
  comment: string;
}

@Component({
  selector: 'app-new-request',
  templateUrl: './new-request.page.html',
  styleUrls: ['./new-request.page.scss'],
  standalone: true,
  imports: [
    CommonModule,
    FormsModule,
    IonContent,
    IonButton,
    IonIcon,
    IonCardContent,
    IonSpinner,
    IonTextarea,
    AppHeaderComponent,
    AppFooterComponent,
    AuthFormComponent,
    TranslatePipe
  ]
})
export class NewRequestPage implements OnInit, OnDestroy, ViewWillEnter {
  private destroy$ = new Subject<void>();
  private t = inject(TranslationService);
  private mediaPermissionService = inject(MediaPermissionService);

  currentStep = signal(1);
  // Which form the sign-in step shows, if the user picked one yet.
  authMode = signal<AuthFormMode | null>(null);
  totalSteps = 5;
  isLoading = signal(false);
  isSubmitting = signal(false);
  registrationEnabled = signal(false);

  schedulingMode = signal<'appointment' | 'queue'>('appointment');
  micPermissionState = signal<MediaPermissionState>('prompt');
  cameraPermissionState = signal<MediaPermissionState>('prompt');
  requestingMediaPermission = signal(false);

  reasons = signal<Reason[]>([]);
  selectedReason = signal<Reason | null>(null);

  availableSlots = signal<Slot[]>([]);
  selectedSlot = signal<Slot | null>(null);
  currentWeekStart = signal<Date>(this.getStartOfWeek(new Date()));

  doctors = signal<Doctor[]>([]);
  selectedDoctor = signal<Doctor | null>(null);

  customFields = signal<CustomField[]>([]);
  customFieldValues: Record<number, string> = {};

  anonymousMode = signal(false);
  nickname = '';
  comment = '';

  private pendingSlot: Slot | null = null;
  private anonymousDiscovery = false;
  private visitedDoctorStep = false;
  private initializedOnce = false;
  // Opened straight on a practitioner (from their sheet): the search step was
  // never shown, so it must not be revealed on the way back.
  private enteredOnDoctor = false;

  stepTitle = computed(() => {
    switch (this.currentStep()) {
      case 1: return this.t.instant('newRequest.selectReason');
      case 2: return this.t.instant('newRequest.selectDoctor');
      case 3: return this.t.instant('newRequest.chooseTimeSlot');
      case 4: return this.t.instant('newRequest.signInToContinue');
      case 5: return this.t.instant('newRequest.reviewAndSubmit');
      default: return this.t.instant('newRequest.newRequest');
    }
  });

  progress = computed(() => this.currentStep() / this.totalSteps);

  groupedSlots = computed(() => {
    const slots = this.availableSlots();
    const grouped: { [date: string]: Slot[] } = {};
    slots.forEach(slot => {
      if (!grouped[slot.date]) {
        grouped[slot.date] = [];
      }
      grouped[slot.date].push(slot);
    });
    return grouped;
  });

  weekDates = computed(() => {
    const start = this.currentWeekStart();
    const dates: Date[] = [];
    for (let i = 0; i < 15; i++) {
      const date = new Date(start);
      date.setDate(start.getDate() + i);
      dates.push(date);
    }
    return dates;
  });

  canGoPreviousWeek = computed(() => {
    const current = this.currentWeekStart();
    const prev = new Date(current);
    prev.setDate(current.getDate() - 15);
    const today = this.getStartOfWeek(new Date());
    return prev >= today;
  });

  constructor(
    private navCtrl: NavController,
    private toastCtrl: ToastController,
    private alertCtrl: AlertController,
    private route: ActivatedRoute,
    private router: Router,
    private doctorService: DoctorService,
    private consultationService: ConsultationService,
    private authService: AuthService,
  ) {}

  ngOnInit() {
    this.initializedOnce = true;

    if (this.tryRestoreDraft()) {
      return;
    }

    const params = this.route.snapshot.queryParamMap;
    const requestedAnon = params.get('anonymous') === '1';
    this.anonymousDiscovery = requestedAnon && !this.authService.isAuthenticatedValue;
    if (requestedAnon) {
      this.anonymousMode.set(true);
    }
    const doctorId = Number(this.readParam(params, 'doctor_id'));

    if (doctorId && !this.anonymousDiscovery) {
      this.enteredOnDoctor = true;
      this.startBooking(doctorId, this.slotFromParams(params, doctorId));
      return;
    }

    this.loadReasons();
  }

  // Query params are whatever the URL holds: a hand-edited or stale link can
  // carry a literal "undefined", which must not be taken for a value.
  private readParam(params: import('@angular/router').ParamMap, name: string): string {
    const value = params.get(name) ?? '';
    return value === 'undefined' || value === 'null' ? '' : value;
  }

  ionViewWillEnter(): void {
    if (!this.initializedOnce) {
      return;
    }
    this.tryRestoreDraft();
  }

  ngOnDestroy() {
    this.destroy$.next();
    this.destroy$.complete();
  }

  private slotFromParams(params: import('@angular/router').ParamMap, doctorId: number): Slot | null {
    const slotDate = this.readParam(params, 'slot_date');
    const slotTime = this.readParam(params, 'slot_time');
    if (!slotDate || !slotTime) {
      return null;
    }
    const duration = Number(this.readParam(params, 'slot_duration')) || 0;
    return {
      date: slotDate,
      start_time: slotTime,
      end_time: this.computeEndTime(slotTime, duration),
      duration,
      user_id: doctorId,
    } as Slot;
  }

  /**
   * Enters the wizard on a known practitioner — from a deep link out of the map
   * or from the search on the first step. The speciality is already settled, so
   * the flow resumes at the reason step; a slot picked upfront is replayed once
   * the reason confirms it lasts as long.
   */
  private startBooking(doctorId: number, slot: Slot | null): void {
    this.isLoading.set(true);

    this.doctorService.getPublicPractitioner(doctorId)
      .pipe(takeUntil(this.destroy$))
      .subscribe({
        next: (doctor) => {
          this.selectedDoctor.set(doctor);
          this.pendingSlot = slot;
          this.loadReasons();
        },
        error: () => {
          this.showToast(this.t.instant('newRequest.failedDoctors'), 'danger');
          this.isLoading.set(false);
        }
      });
  }

  loadReasons(): void {
    this.isLoading.set(true);
    this.doctorService.getReasons(this.anonymousDiscovery)
      .pipe(takeUntil(this.destroy$))
      .subscribe({
        next: (reasons) => {
          this.reasons.set(reasons);
          this.isLoading.set(false);
        },
        error: () => {
          this.showToast(this.t.instant('newRequest.failedReasons'), 'danger');
          this.isLoading.set(false);
        }
      });
  }

  setSchedulingMode(mode: 'appointment' | 'queue'): void {
    this.schedulingMode.set(mode);
    if (mode === 'queue') {
      this.selectedSlot.set(null);
      this.selectedDoctor.set(null);
    }
  }

  toggleAnonymousMode(): void {
    this.anonymousMode.update(v => !v);
  }

  async refreshMediaPermissionStates(): Promise<void> {
    const states = await this.mediaPermissionService.queryStates();
    this.micPermissionState.set(states.microphone);
    this.cameraPermissionState.set(states.camera);
  }

  isCallReasonSelected(): boolean {
    const reason = this.selectedReason();
    return !!reason && reason.name.toLowerCase().includes('call');
  }

  async grantCallPermissions(): Promise<void> {
    this.requestingMediaPermission.set(true);
    try {
      const result = await this.mediaPermissionService.requestMediaAccess({
        audio: true,
        video: !this.anonymousMode(),
      });
      await this.refreshMediaPermissionStates();
      if (result.audioGranted) {
        this.showToast(this.t.instant('newRequest.mediaCheckGranted'), 'success');
      } else {
        this.showToast(this.t.instant('newRequest.mediaCheckDenied'), 'warning');
      }
    } finally {
      this.requestingMediaPermission.set(false);
    }
  }

  selectReason(reason: Reason): void {
    this.selectedReason.set(reason);

    if (reason.skip_doctor_selection) {
      this.selectedDoctor.set(null);
    }

    if (this.schedulingMode() === 'queue' || reason.assignment_method !== 'appointment') {
      this.selectedSlot.set(null);
      this.selectedDoctor.set(null);
      this.proceedToRecapOrAuth();
      return;
    }

    const pending = this.pendingSlot;
    if (pending && !reason.skip_doctor_selection && pending.duration === reason.duration) {
      this.selectedSlot.set(pending);
      this.pendingSlot = null;
      this.proceedToRecapOrAuth();
      return;
    }
    this.pendingSlot = null;

    if (reason.skip_doctor_selection || this.selectedDoctor()) {
      this.visitedDoctorStep = false;
      this.loadAvailableSlots(reason.id);
      this.currentStep.set(3);
    } else {
      this.visitedDoctorStep = true;
      this.loadDoctors(reason.id);
      this.currentStep.set(2);
    }
  }

  private loadDoctors(reasonId: number): void {
    this.isLoading.set(true);
    this.doctorService.getDoctorsByReason(reasonId, this.anonymousDiscovery)
      .pipe(takeUntil(this.destroy$))
      .subscribe({
        next: (doctors) => {
          this.doctors.set(doctors);
          this.isLoading.set(false);
        },
        error: () => {
          this.showToast(this.t.instant('newRequest.failedDoctors'), 'danger');
          this.isLoading.set(false);
        }
      });
  }

  selectDoctor(doctor: Doctor): void {
    this.selectedDoctor.set(doctor);
  }

  proceedWithDoctor(): void {
    const reason = this.selectedReason();
    if (reason && this.selectedDoctor()) {
      this.loadAvailableSlots(reason.id);
      this.currentStep.set(3);
    }
  }

  skipDoctor(): void {
    const reason = this.selectedReason();
    if (reason && reason.skip_doctor_selection) {
      this.selectedDoctor.set(null);
      this.loadAvailableSlots(reason.id);
      this.currentStep.set(3);
    }
  }

  private formatSlotIstIso(slot: Slot): string {
    return `${slot.date}T${slot.start_time}+05:30`;
  }

  isDoctorSelected(doctor: Doctor): boolean {
    const selected = this.selectedDoctor();
    if (!selected || !doctor) {
      return false;
    }
    const selectedId = (selected as any).pk ?? selected.id;
    const doctorId = (doctor as any).pk ?? doctor.id;
    return selectedId === doctorId;
  }

  getDoctorFullName(doctor: Doctor): string {
    return `${doctor.first_name || ''} ${doctor.last_name || ''}`.trim() || doctor.email || 'Campus Counsellor';
  }

  loadAvailableSlots(reasonId: number): void {
    this.isLoading.set(true);
    const fromDate = this.formatDate(this.currentWeekStart());
    const params: { from_date: string; user_id?: number; anonymous?: string } = { from_date: fromDate };
    if (this.anonymousDiscovery) {
      params.anonymous = '1';
    }
    const doctor = this.selectedDoctor();
    if (doctor) {
      params.user_id = (doctor as any).pk ?? doctor.id;
    }
    this.doctorService.getAvailableSlots(reasonId, params)
      .pipe(takeUntil(this.destroy$))
      .subscribe({
        next: (slots) => {
          const now = Date.now();
          const upcomingSlots = slots.filter(slot => {
            return new Date(this.formatSlotIstIso(slot)).getTime() > now;
          });
          this.availableSlots.set(upcomingSlots);
          this.isLoading.set(false);
        },
        error: () => {
          this.showToast(this.t.instant('newRequest.failedSlots'), 'danger');
          this.isLoading.set(false);
        }
      });
  }

  selectSlot(slot: Slot): void {
    this.selectedSlot.set(slot);
  }

  nextWeek(): void {
    const current = this.currentWeekStart();
    const next = new Date(current);
    next.setDate(current.getDate() + 15);
    this.currentWeekStart.set(next);
    const reason = this.selectedReason();
    if (reason) {
      this.loadAvailableSlots(reason.id);
    }
  }

  previousWeek(): void {
    const current = this.currentWeekStart();
    const prev = new Date(current);
    prev.setDate(current.getDate() - 15);
    const today = this.getStartOfWeek(new Date());
    if (prev >= today) {
      this.currentWeekStart.set(prev);
      const reason = this.selectedReason();
      if (reason) {
        this.loadAvailableSlots(reason.id);
      }
    }
  }

  proceedToRecapOrAuth(): void {
    this.loadCustomFields();
    if (!this.authService.isAuthenticatedValue && !this.anonymousMode()) {
      this.showAuthStep();
      return;
    }
    this.currentStep.set(5);
    if (this.isCallReasonSelected()) {
      void this.refreshMediaPermissionStates();
    }
  }

  /** Ask for a sign in, inside the wizard, on a fresh choice of form. */
  private showAuthStep(): void {
    this.authMode.set(null);
    this.currentStep.set(4);
    this.authService.getConfig().subscribe({
      next: (config: any) => {
        if (!config) return;
        this.registrationEnabled.set(!!config.registration_enabled && !config.force_temporary_patients);
      },
    });
  }

  setAuthMode(mode: AuthFormMode): void {
    this.authMode.set(mode);
  }

  clearAuthMode(): void {
    this.authMode.set(null);
  }

  // Signed in without ever leaving the wizard: straight on to the recap.
  onAuthenticated(): void {
    this.authMode.set(null);
    this.currentStep.set(5);
    if (this.isCallReasonSelected()) {
      void this.refreshMediaPermissionStates();
    }
  }

  async continueAnonymously(): Promise<void> {
    if (this.currentStep() === 4) {
      this.anonymousMode.set(true);
      this.currentStep.set(5);
      if (this.isCallReasonSelected()) {
        void this.refreshMediaPermissionStates();
      }
      return;
    }
    const reason = this.selectedReason();
    const slot = this.selectedSlot();
    const doctor = this.selectedDoctor();
    const isQueue = this.schedulingMode() === 'queue' || (reason?.assignment_method === 'queue');

    if (!reason || (!isQueue && (!doctor || !slot))) {
      this.showToast(this.t.instant('newRequest.selectReasonWarning'), 'warning');
      return;
    }

    this.isSubmitting.set(true);
    const mode: 'call' | 'chat' = reason.name.toLowerCase().includes('call') ? 'call' : 'chat';
    const payload: {
      reason_id: number;
      mode: 'call' | 'chat';
      scheduling_mode: 'appointment' | 'queue';
      expected_at?: string;
      expected_with_id?: number;
      nickname?: string;
      comment?: string;
    } = {
      reason_id: reason.id,
      mode,
      scheduling_mode: isQueue ? 'queue' : 'appointment',
    };

    if (!isQueue && slot && doctor) {
      payload.expected_at = this.formatSlotIstIso(slot);
      payload.expected_with_id = (doctor as any).pk ?? doctor.id;
    }

    if (this.nickname.trim()) {
      payload.nickname = this.nickname.trim();
    }
    if (this.comment.trim()) {
      payload.comment = this.comment.trim();
    }

    try {
      const response = await firstValueFrom(this.authService.startAnonymousSession(payload));
      this.isSubmitting.set(false);
      await this.showToast(
        isQueue
          ? `Joined FIFO walk-in queue (Position #${response.queue_position ?? 1}). All data is temporary.`
          : 'Anonymous session booked. All data is temporary and erased when the session ends.',
        'success'
      );
      if (response.consultation_id) {
        this.navCtrl.navigateRoot(['/home'], { queryParams: { openChat: response.consultation_id } });
      } else {
        this.navCtrl.navigateRoot(['/home'], { queryParams: { highlightRequest: response.request_id } });
      }
    } catch (error: any) {
      this.isSubmitting.set(false);
      this.showToast(
        error?.error?.error || error?.error?.detail || this.t.instant('newRequest.submitError'),
        'danger'
      );
    }
  }

  // Resetting a password does need another page, so the request is stashed and
  // replayed when the user comes back signed in.
  goToForgotPassword(identifier: string): void {
    this.saveDraft();
    this.router.navigate(['/forgot-password'], {
      queryParams: { email: identifier, action: 'completeBooking' },
    });
  }

  private saveDraft(): void {
    const draft: BookingDraft = {
      doctor: this.selectedDoctor(),
      reason: this.selectedReason(),
      slot: this.selectedSlot(),
      schedulingMode: this.schedulingMode(),
      anonymousMode: this.anonymousMode(),
      customFieldValues: this.customFieldValues,
      comment: this.comment,
    };
    try {
      sessionStorage.setItem(BOOKING_DRAFT_KEY, JSON.stringify(draft));
    } catch {
    }
  }

  private tryRestoreDraft(): boolean {
    let raw: string | null = null;
    try {
      raw = sessionStorage.getItem(BOOKING_DRAFT_KEY);
    } catch {
      return false;
    }
    if (!raw) return false;

    try {
      const draft: BookingDraft = JSON.parse(raw);
      this.selectedDoctor.set(draft.doctor ?? null);
      this.selectedReason.set(draft.reason ?? null);
      this.selectedSlot.set(draft.slot ?? null);
      if (draft.schedulingMode) {
        this.schedulingMode.set(draft.schedulingMode);
      }
      if (draft.anonymousMode !== undefined) {
        this.anonymousMode.set(draft.anonymousMode);
      }
      this.customFieldValues = draft.customFieldValues ?? {};
      this.comment = draft.comment ?? '';
      sessionStorage.removeItem(BOOKING_DRAFT_KEY);
      this.loadCustomFields();
      this.currentStep.set(5);
      return true;
    } catch {
      try { sessionStorage.removeItem(BOOKING_DRAFT_KEY); } catch { }
      return false;
    }
  }

  loadCustomFields(): void {
    const fields = this.selectedReason()?.custom_fields ?? [];
    this.customFields.set(fields);
  }

  goBack(): void {
    const step = this.currentStep();
    switch (step) {
      case 1:
        if (this.enteredOnDoctor) {
          this.leaveToDoctor();
        } else {
          this.navCtrl.back();
        }
        break;
      case 2:
        this.currentStep.set(1);
        break;
      case 3:
        this.currentStep.set(this.visitedDoctorStep ? 2 : 1);
        break;
      case 4:
        // Inside a form: step back to the choice between signing in and up.
        if (this.authMode()) {
          this.clearAuthMode();
        } else {
          this.currentStep.set(3);
        }
        break;
      case 5: {
        const reason = this.selectedReason();
        if (this.schedulingMode() !== 'queue' && reason && reason.assignment_method === 'appointment') {
          this.currentStep.set(3);
        } else {
          this.currentStep.set(1);
        }
        break;
      }
    }
  }

  /**
   * Back out of a wizard that was opened straight on a practitioner: pop the
   * history when there is one, otherwise go to that practitioner's sheet, which
   * is where the wizard would have been opened from.
   */
  private leaveToDoctor(): void {
    if (window.history.length > 1) {
      this.navCtrl.back();
      return;
    }

    const pk = this.selectedDoctor()?.pk;
    this.navCtrl.navigateBack(pk ? ['/practitioners', pk, 'public'] : '/home');
  }

  async confirmCancel(): Promise<void> {
    const alert = await this.alertCtrl.create({
      // Confirmation dialogs must be answered, not dismissed by a stray click.
      backdropDismiss: false,
      header: this.t.instant('newRequest.cancelConfirmTitle'),
      message: this.t.instant('newRequest.cancelConfirmMessage'),
      buttons: [
        { text: this.t.instant('newRequest.cancelConfirmStay'), role: 'cancel' },
        {
          text: this.t.instant('newRequest.cancelConfirmLeave'),
          role: 'destructive',
          handler: () => this.exitWizard(),
        },
      ],
    });
    await alert.present();
  }

  // Drop the draft too, otherwise ionViewWillEnter would restore the wizard on
  // the review step the next time the page is opened.
  private exitWizard(): void {
    try {
      sessionStorage.removeItem(BOOKING_DRAFT_KEY);
    } catch {
    }
    this.navCtrl.navigateBack(this.authService.isAuthenticatedValue ? '/home' : '/login');
  }

  async submitRequest(): Promise<void> {
    const reason = this.selectedReason();
    const slot = this.selectedSlot();
    const doctor = this.selectedDoctor();

    if (!reason) {
      this.showToast(this.t.instant('newRequest.selectReasonWarning'), 'warning');
      return;
    }

    if (this.anonymousMode()) {
      await this.continueAnonymously();
      return;
    }

    if (!this.authService.isAuthenticatedValue) {
      // The session lapsed between the sign-in step and the submission: ask
      // again here, the request is kept as it stands.
      this.saveDraft();
      this.showAuthStep();
      return;
    }

    const isQueue = this.schedulingMode() === 'queue' || reason.assignment_method === 'queue';
    const mode: 'call' | 'chat' = reason.name.toLowerCase().includes('call') ? 'call' : 'chat';

    const requestData: ConsultationRequestData = {
      reason_id: reason.id,
      scheduling_mode: isQueue ? 'queue' : 'appointment',
      mode,
      type: 'online',
      comment: this.comment.trim() || ''
    };

    if (!isQueue) {
      let expectedAt: string;
      if (slot) {
        expectedAt = this.formatSlotIstIso(slot);
      } else {
        const tomorrow = new Date();
        tomorrow.setDate(tomorrow.getDate() + 1);
        tomorrow.setHours(9, 0, 0, 0);
        expectedAt = tomorrow.toISOString();
      }
      requestData.expected_at = expectedAt;

      if (doctor) {
        requestData.expected_with_id = (doctor as any).pk ?? doctor.id;
      }
    }

    const cfPayload = Object.entries(this.customFieldValues)
      .filter(([_, value]) => value !== '' && value !== null && value !== undefined)
      .map(([fieldId, value]) => ({ field: parseInt(fieldId, 10), value }));
    if (cfPayload.length > 0) {
      requestData.custom_fields = cfPayload;
    }

    this.isSubmitting.set(true);
    this.consultationService.createConsultationRequest(requestData)
      .pipe(takeUntil(this.destroy$))
      .subscribe({
        next: (createdRequest) => {
          this.showToast(this.t.instant('newRequest.submitSuccess'), 'success');
          const requestId = (createdRequest as any).pk ?? (createdRequest as any).id;
          this.navCtrl.navigateBack('/home', {
            queryParams: { highlightRequest: requestId }
          });
        },
        error: () => {
          this.showToast(this.t.instant('newRequest.submitFailed'), 'danger');
          this.isSubmitting.set(false);
        }
      });
  }

  private getStartOfWeek(date: Date): Date {
    const d = new Date(date);
    const day = d.getDay();
    const diff = d.getDate() - day + (day === 0 ? -6 : 1);
    d.setDate(diff);
    d.setHours(0, 0, 0, 0);
    return d;
  }

  private formatDate(date: Date): string {
    const y = date.getFullYear();
    const m = (date.getMonth() + 1).toString().padStart(2, '0');
    const d = date.getDate().toString().padStart(2, '0');
    return `${y}-${m}-${d}`;
  }

  private computeEndTime(startTime: string, durationMinutes: number): string {
    const [h, m] = startTime.split(':').map(Number);
    const total = h * 60 + m + durationMinutes;
    const eh = Math.floor(total / 60) % 24;
    const em = total % 60;
    return `${eh.toString().padStart(2, '0')}:${em.toString().padStart(2, '0')}:00`;
  }

  formatDisplayDate(date: Date): string {
    return date.toLocaleDateString(this.t.currentLanguage(), { weekday: 'short', month: 'short', day: 'numeric' });
  }

  formatDayName(date: Date): string {
    return date.toLocaleDateString(this.t.currentLanguage(), { weekday: 'short' });
  }

  formatDayNumber(date: Date): string {
    return date.getDate().toString();
  }

  isToday(date: Date): boolean {
    const today = new Date();
    return date.getDate() === today.getDate() &&
           date.getMonth() === today.getMonth() &&
           date.getFullYear() === today.getFullYear();
  }

  isPastDate(date: Date): boolean {
    const today = new Date();
    today.setHours(0, 0, 0, 0);
    const d = new Date(date);
    d.setHours(0, 0, 0, 0);
    return d < today;
  }

  formatSlotTime(slot: Slot): string {
    return `${slot.start_time.substring(0, 5)} - ${slot.end_time.substring(0, 5)}`;
  }

  getSlotsForDate(date: Date): Slot[] {
    const dateStr = this.formatDate(date);
    return this.groupedSlots()[dateStr] || [];
  }

  isSlotSelected(slot: Slot): boolean {
    const selected = this.selectedSlot();
    return selected !== null &&
      selected.date === slot.date &&
      selected.start_time === slot.start_time &&
      selected.user_id === slot.user_id;
  }

  getExpectedDateTime(): string {
    if (this.schedulingMode() === 'queue' || this.selectedReason()?.assignment_method === 'queue') {
      return this.t.instant('newRequest.joinQueue');
    }
    const slot = this.selectedSlot();
    if (slot) {
      const date = new Date(`${slot.date}T${slot.start_time}`);
      return date.toLocaleString(this.t.currentLanguage(), {
        weekday: 'short',
        month: 'short',
        day: 'numeric',
        hour: '2-digit',
        minute: '2-digit'
      });
    }
    return this.t.instant('newRequest.notSelectedSystemAssign');
  }

  private async showToast(message: string, color: string = 'primary'): Promise<void> {
    const toast = await this.toastCtrl.create({
      message,
      duration: 2000,
      color
    });
    toast.present();
  }
}
