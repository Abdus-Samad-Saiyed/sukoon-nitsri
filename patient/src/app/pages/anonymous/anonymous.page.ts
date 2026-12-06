import { Component, OnDestroy, OnInit, computed, inject, signal } from '@angular/core';
import { CommonModule } from '@angular/common';
import { FormsModule } from '@angular/forms';
import {
  IonContent,
  IonIcon,
  IonInput,
  IonItem,
  IonSpinner,
  IonTextarea,
  NavController,
} from '@ionic/angular/standalone';
import { Subject, firstValueFrom, takeUntil } from 'rxjs';
import { AuthService } from '../../core/services/auth.service';
import { DoctorService } from '../../core/services/doctor.service';
import { Reason } from '../../core/models/consultation.model';
import { AuthBrandingComponent } from '../../shared/components/auth-branding/auth-branding.component';
import { RoleSwitchComponent } from '../../shared/components/role-switch/role-switch.component';
import { PwaInstallPromptComponent } from '../../shared/components/pwa-install-prompt/pwa-install-prompt.component';

type SessionTypeChoice = 'chat' | 'call';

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

  nickname = '';
  comment = '';

  isLoadingReasons = signal(true);
  submittingType = signal<SessionTypeChoice | null>(null);
  errorMessage = signal<string | null>(null);
  existingSessionAvailable = signal(false);

  reasons = signal<Reason[]>([]);
  chatReason = computed(() =>
    this.reasons().find((r) => r.assignment_method === 'queue') || null
  );
  callReason = computed(() =>
    this.reasons().find((r) => r.assignment_method === 'appointment') || null
  );

  ngOnInit(): void {
    void this.checkExistingAnonymousSession();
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
      return;
    }
    void this.navCtrl.navigateForward('/new-request', {
      queryParams: { anonymous: '1' },
      replaceUrl: true,
    });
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
        },
        error: () => {
          this.isLoadingReasons.set(false);
        },
      });
  }

  async startSessionType(choice: SessionTypeChoice): Promise<void> {
    if (this.submittingType()) {
      return;
    }

    this.errorMessage.set(null);
    this.submittingType.set(choice);

    const payload: {
      mode: SessionTypeChoice;
      nickname?: string;
      reason_id?: number;
      comment?: string;
    } = { mode: choice };

    const cleanAlias = this.nickname.trim();
    if (cleanAlias) {
      payload.nickname = cleanAlias;
    }
    const cleanComment = this.comment.trim();
    if (cleanComment) {
      payload.comment = cleanComment;
    }

    const matchingReason = choice === 'call' ? this.callReason() : this.chatReason();
    if (matchingReason) {
      payload.reason_id = matchingReason.id;
    }

    try {
      const response = await firstValueFrom(this.authService.startAnonymousSession(payload));
      this.existingSessionAvailable.set(false);

      if (choice === 'call' && response.appointment_id) {
        await this.navCtrl.navigateRoot(
          [`/consultation/${response.consultation_id}/video`],
          {
            queryParams: { appointmentId: response.appointment_id },
            replaceUrl: true,
          }
        );
      } else {
        await this.navCtrl.navigateRoot(['/home'], {
          queryParams: { openChat: response.consultation_id },
          replaceUrl: true,
        });
      }
    } catch (err: any) {
      this.errorMessage.set(
        err?.error?.error ||
          err?.error?.detail ||
          'Could not connect you to a counsellor right now. Please try again.'
      );
    } finally {
      this.submittingType.set(null);
    }
  }

  goToLogin(): void {
    this.navCtrl.navigateRoot('/login');
  }
}
