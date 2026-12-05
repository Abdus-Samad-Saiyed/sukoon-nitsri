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
    }

    .role-switch {
      display: flex;
      justify-content: center;
      margin-top: 12px;
    }

    .role-switch-link {
      display: inline-flex;
      align-items: center;
      gap: 6px;
      font-size: 0.85rem;
      font-weight: 500;
      color: var(--app-text-secondary, #64748b);
      text-decoration: none;
      padding: 4px 10px;
      border-radius: 8px;
      transition: color 0.16s ease, background-color 0.16s ease;

      ion-icon {
        font-size: 16px;
      }

      &:hover {
        color: var(--ion-color-primary, #0e7490);
        background: var(--ion-color-primary-bg, rgba(14, 116, 144, 0.08));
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
