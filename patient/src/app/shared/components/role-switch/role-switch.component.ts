import { Component } from "@angular/core";
import { Capacitor } from "@capacitor/core";
import { IonIcon } from "@ionic/angular/standalone";
import { TranslatePipe } from "@ngx-translate/core";

@Component({
  selector: "app-role-switch",
  standalone: true,
  imports: [IonIcon, TranslatePipe],
  template: `
    @if (!isNative) {
      <div class="role-switch">
        <a href="/" class="role-switch-link">
          <ion-icon name="arrow-back-outline" aria-hidden="true"></ion-icon>
          <span>{{ 'login.changeRole' | translate }}</span>
        </a>
      </div>
    }
  `,
  styles: [`
    :host {
      display: block;
      width: 100%;
    }

    .role-switch {
      display: flex;
      justify-content: center;
      margin-top: 16px;
      padding-top: 14px;
      border-top: 1px solid var(--app-border-color, #e2e8f0);
    }

    .role-switch-link {
      display: inline-flex;
      align-items: center;
      justify-content: center;
      gap: 8px;
      width: 100%;
      min-height: 44px;
      font-size: 0.92rem;
      font-weight: 600;
      color: var(--ion-color-primary, #0e7490);
      background: rgba(14, 116, 144, 0.06);
      border: 1.5px solid rgba(14, 116, 144, 0.45);
      text-decoration: none;
      padding: 10px 16px;
      border-radius: 10px;
      transition: color 0.16s ease, background-color 0.16s ease, border-color 0.16s ease;

      ion-icon {
        font-size: 18px;
      }

      &:hover {
        color: #ffffff;
        background: var(--ion-color-primary, #0e7490);
        border-color: var(--ion-color-primary, #0e7490);
      }

      &:focus-visible {
        outline: 2px solid var(--ion-color-primary, #0e7490);
        outline-offset: 2px;
      }
    }
  `],
})
export class RoleSwitchComponent {
  readonly isNative = Capacitor.isNativePlatform();
}
