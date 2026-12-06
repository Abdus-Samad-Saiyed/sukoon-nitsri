import { Component, Input, inject } from '@angular/core';
import { PwaInstallService } from '../../../core/services/pwa-install.service';

@Component({
  selector: 'app-pwa-install-prompt',
  standalone: true,
  template: `
    @if (pwa.showPrompt()) {
      <aside class="pwa-banner" [class.pwa-banner--compact]="compact" role="region" aria-label="Install Counsellor app">
        <div class="pwa-banner__top">
          <div class="pwa-banner__icon" aria-hidden="true">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
              <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4" />
              <polyline points="7 10 12 15 17 10" />
              <line x1="12" y1="15" x2="12" y2="3" />
            </svg>
          </div>
          <div class="pwa-banner__copy">
            <p class="pwa-banner__title">Install Counsellor App</p>
            <p class="pwa-banner__desc">
              @if (pwa.isIos() && !pwa.canNativeInstall()) {
                Tap <strong>Share</strong> then <strong>Add to Home Screen</strong> for instant notifications &amp; calls.
              } @else {
                Install Sukoon Counsellor on your device for instant session alerts &amp; one-click launch.
              }
            </p>
          </div>
          <button
            type="button"
            class="pwa-banner__close"
            aria-label="Dismiss install prompt"
            (click)="pwa.dismiss()">
            ×
          </button>
        </div>

        @if (!pwa.isIos() || pwa.canNativeInstall()) {
          <div class="pwa-banner__actions">
            <button type="button" class="pwa-banner__cta" (click)="pwa.promptInstall()">
              {{ pwa.canNativeInstall() ? 'Install App' : 'How to Install' }}
            </button>
            <button type="button" class="pwa-banner__later" (click)="pwa.dismiss()">
              Not now
            </button>
          </div>
        }

        @if (pwa.showManualGuide() && !pwa.canNativeInstall()) {
          <p class="pwa-banner__guide">
            @if (pwa.isIos()) {
              Tap the Safari Share button and pick <strong>Add to Home Screen</strong>.
            } @else {
              Open your browser menu (<strong>⋮</strong> or the address bar install icon) and select <strong>Install Sukoon Counsellor</strong>.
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

    .pwa-banner {
      margin-top: 16px;
      padding: 12px 14px;
      border-radius: 12px;
      background: linear-gradient(135deg, #ecfeff 0%, #f8fafc 100%);
      border: 1px solid #a5f3fc;
      color: #0f172a;
    }

    .pwa-banner--compact {
      margin-top: 0;
      margin-bottom: 16px;
    }

    .pwa-banner__top {
      display: flex;
      align-items: flex-start;
      gap: 10px;
    }

    .pwa-banner__icon {
      flex-shrink: 0;
      width: 34px;
      height: 34px;
      border-radius: 9px;
      background: #0e7490;
      color: #ffffff;
      display: flex;
      align-items: center;
      justify-content: center;
    }

    .pwa-banner__icon svg {
      width: 18px;
      height: 18px;
    }

    .pwa-banner__copy {
      flex: 1;
      min-width: 0;
    }

    .pwa-banner__title {
      margin: 0;
      font-size: 0.9rem;
      font-weight: 700;
      color: #0e7490;
    }

    .pwa-banner__desc {
      margin: 2px 0 0;
      font-size: 0.8rem;
      line-height: 1.38;
      color: #475569;
    }

    .pwa-banner__close {
      background: transparent;
      border: none;
      color: #64748b;
      font-size: 20px;
      line-height: 1;
      padding: 2px 6px;
      cursor: pointer;
      border-radius: 6px;
    }

    .pwa-banner__close:hover {
      background: rgba(14, 116, 144, 0.1);
      color: #0f172a;
    }

    .pwa-banner__actions {
      display: flex;
      align-items: center;
      gap: 8px;
      margin-top: 10px;
    }

    .pwa-banner__cta {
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
    }

    .pwa-banner__cta:hover {
      background: #0891b2;
    }

    .pwa-banner__later {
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

    .pwa-banner__later:hover {
      background: #f1f5f9;
    }

    .pwa-banner__guide {
      margin: 10px 0 0;
      padding: 8px 10px;
      border-radius: 8px;
      background: rgba(255, 255, 255, 0.9);
      border: 1px dashed #67e8f9;
      font-size: 0.79rem;
      line-height: 1.4;
      color: #334155;
    }
  `],
})
export class PwaInstallPrompt {
  @Input() compact = false;
  readonly pwa = inject(PwaInstallService);
}
