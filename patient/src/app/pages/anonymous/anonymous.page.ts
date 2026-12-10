import { Component, OnInit, inject, signal } from '@angular/core';
import { IonContent, IonSpinner, NavController } from '@ionic/angular/standalone';
import { AuthService } from '../../core/services/auth.service';
import { AuthBrandingComponent } from '../../shared/components/auth-branding/auth-branding.component';
import { RoleSwitchComponent } from '../../shared/components/role-switch/role-switch.component';

@Component({
  selector: 'app-anonymous',
  templateUrl: './anonymous.page.html',
  styleUrls: ['./anonymous.page.scss'],
  standalone: true,
  imports: [IonContent, IonSpinner, AuthBrandingComponent, RoleSwitchComponent],
})
export class AnonymousPage implements OnInit {
  private authService = inject(AuthService);
  private navCtrl = inject(NavController);
  readonly existingSessionAvailable = signal(false);
  readonly namedSessionAvailable = signal(false);
  readonly namedUserEmail = signal('');
  readonly switchingSession = signal(false);

  async ngOnInit(): Promise<void> {
    await this.authService.authReady;
    const currentUser = this.authService.currentUserValue;
    if (this.authService.isAuthenticatedValue && currentUser?.temporary) {
      this.existingSessionAvailable.set(true);
      return;
    }
    if (this.authService.isAuthenticatedValue && currentUser && !currentUser.temporary) {
      this.namedUserEmail.set(currentUser.email || 'your campus account');
      this.namedSessionAvailable.set(true);
      return;
    }

    await this.navCtrl.navigateRoot('/new-request', {
      queryParams: { anonymous: '1' },
      replaceUrl: true,
    });
  }

  continueExistingSession(): void {
    void this.navCtrl.navigateRoot('/home');
  }

  async switchToAnonymous(): Promise<void> {
    if (this.switchingSession()) return;
    this.switchingSession.set(true);
    try {
      await this.authService.logout();
      await this.navCtrl.navigateRoot('/new-request', {
        queryParams: { anonymous: '1' },
        replaceUrl: true,
      });
    } finally {
      this.switchingSession.set(false);
    }
  }
}
