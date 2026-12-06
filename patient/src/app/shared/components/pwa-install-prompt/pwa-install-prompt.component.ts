import { Component, Input, inject } from '@angular/core';
import { IonIcon } from '@ionic/angular/standalone';
import { PwaInstallService } from '../../../core/services/pwa-install.service';

@Component({
  selector: 'app-pwa-install-prompt',
  standalone: true,
  imports: [IonIcon],
  template: `
    @if (pwa.showPrompt()) {
      <aside class="pwa-prompt" [class.pwa-prompt--compact]="compact" role="region" aria-label="Install Sukoon app">
        <div class="pwa-prompt__main">
          <div class="pwa-prompt__icon" aria-hidden="true">
            <ion-icon name="download-outline"></ion-icon>
          </div>
          <div class="pwa-prompt__copy">
            <p class="pwa-prompt__title">Install Sukoon App</p>
            @if (pwa.isIos() && !pwa.canNativeInstall()) {
              <p class="pwa-prompt__desc">
                Tap <strong>Share</strong> then <strong>Add to Home Screen</strong> for faster access and call alerts.
              </p>
            } @else {
              <p class="pwa-prompt__desc">
                Add Sukoon to your home screen for one-tap access and session notifications.
              </p>
            }
          </div>
          <button
            type="button"
            class="pwa-prompt__dismiss"
            aria-label="Dismiss install prompt"
            (click)="pwa.dismiss()">
            <ion-icon name="close-outline" aria-hidden="true"></ion-icon>
          </button>
        </div>

        @if (!pwa.isIos() || pwa.canNativeInstall()) {
          <div class="pwa-prompt__actions">
            <button type="button" class="pwa-prompt__cta" (click)="pwa.promptInstall()">
              <ion-icon name="download-outline" aria-hidden="true"></ion-icon>
              <span>{{ pwa.canNativeInstall() ? 'Install App' : 'How to Install' }}</span>
            </button>
            <button type="button" class="pwa-prompt__later" (click)="pwa.dismiss()">
              Not now
            </button>
          </div>
        }

        @if (pwa.showManualGuide() && !pwa.canNativeInstall()) {
          <p class="pwa-prompt__guide">
            @if (pwa.isIos()) {
              Open Safari's Share menu (⎋) and select <strong>Add to Home Screen</strong>.
            } @else {
              Use your browser menu (<strong>⋮</strong> or the address bar install icon) and choose <strong>Install Sukoon</strong> or <strong>Add to Home screen</strong>.
            }
          </p>
        }
      </aside>
    }
  `,
  styles: [`
    :host {
      display: block;
      width: 100%;
    }

    .pwa-prompt {
      margin-top: 16px;
      padding: 12px 14px;
      border-radius: 12px;
      background: linear-gradient(135deg, #ecfeff 0%, #f0f9ff 100%);
      border: 1px solid #a5f3fc;
      color: #0f172a;
    }

    .pwa-prompt--compact {
      margin-top: 0;
      margin-bottom: 16px;
      box-shadow: 0 2px 10px rgba(14, 116, 144, 0.08);
    }

    .pwa-prompt__main {
      display: flex;
      align-items: flex-start;
      gap: 10px;
    }

    .pwa-prompt__icon {
      flex-shrink: 0;
      width: 34px;
      height: 34px;
      border-radius: 9px;
      background: #0e7490;
      color: #ffffff;
      display: flex;
      align-items: center;
      justify-content: center;
      font-size: 18px;
    }

    .pwa-prompt__copy {
      flex: 1;
      min-width: 0;
    }

    .pwa-prompt__title {
      margin: 0;
      font-size: 0.9rem;
      font-weight: 700;
      color: #0e7490;
    }

    .pwa-prompt__desc {
      margin: 2px 0 0;
      font-size: 0.8rem;
      line-height: 1.35;
      color: #334155;
    }

    .pwa-prompt__dismiss {
      flex-shrink: 0;
      background: transparent;
      border: none;
      color: #64748b;
      padding: 4px;
      cursor: pointer;
      border-radius: 6px;
      display: inline-flex;
      align-items: center;
      justify-content: center;
      font-size: 18px;
    }

    .pwa-prompt__dismiss:hover {
      background: rgba(14, 116, 144, 0.1);
      color: #0f172a;
    }

    .pwa-prompt__actions {
      display: flex;
      align-items: center;
      gap: 8px;
      margin-top: 10px;
    }

    .pwa-prompt__cta {
      display: inline-flex;
      align-items: center;
      justify-content: center;
      gap: 6px;
      flex: 1;
      min-height: 36px;
      padding: 8px 12px;
      border: none;
      border-radius: 9px;
      background: #0e7490;
      color: #ffffff;
      font-size: 0.84rem;
      font-weight: 600;
      cursor: pointer;
      transition: background-color 0.15s ease;
    }

    .pwa-prompt__cta:hover {
      background: #0891b2;
    }

    .pwa-prompt__later {
      min-height: 36px;
      padding: 8px 12px;
      border-radius: 9px;
      border: 1px solid #cbd5e1;
      background: #ffffff;
      color: #475569;
      font-size: 0.82rem;
      font-weight: 600;
      cursor: pointer;
    }

    .pwa-prompt__later:hover {
      background: #f8fafc;
    }

    .pwa-prompt__guide {
      margin: 10px 0 0;
      padding: 8px 10px;
      border-radius: 8px;
      background: rgba(255, 255, 255, 0.85);
      border: 1px dashed #67e8f9;
      font-size: 0.79rem;
      line-height: 1.4;
      color: #334155;
    }
  `],
})
export class PwaInstallPromptComponent {
  @Input() compact = false;
  readonly pwa = inject(PwaInstallService);
}
