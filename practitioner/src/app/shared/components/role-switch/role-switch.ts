import { Component } from '@angular/core';
import { TranslatePipe } from '@ngx-translate/core';

@Component({
  selector: 'app-role-switch',
  standalone: true,
  imports: [TranslatePipe],
  template: `
    <div class="role-switch">
      <a href="/" class="role-switch-link">
        <svg
          width="15"
          height="15"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          stroke-width="2"
          stroke-linecap="round"
          stroke-linejoin="round"
          aria-hidden="true">
          <path d="M19 12H5" />
          <path d="M12 19l-7-7 7-7" />
        </svg>
        <span>{{ 'login.changeRole' | translate }}</span>
      </a>
    </div>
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
      border-top: 1px solid var(--slate-200, #e2e8f0);
    }

    .role-switch-link {
      display: inline-flex;
      align-items: center;
      justify-content: center;
      gap: 8px;
      width: 100%;
      min-height: 44px;
      font-size: 14px;
      font-weight: 600;
      color: var(--primary-700, #0e7490);
      background: var(--primary-50, rgba(14, 116, 144, 0.06));
      border: 1.5px solid rgba(14, 116, 144, 0.45);
      text-decoration: none;
      padding: 10px 16px;
      border-radius: 10px;
      transition: color 0.16s ease, background-color 0.16s ease, border-color 0.16s ease;

      &:hover {
        color: #ffffff;
        background: var(--primary-700, #0e7490);
        border-color: var(--primary-700, #0e7490);
      }

      &:focus-visible {
        outline: 2px solid var(--primary-700, #0e7490);
        outline-offset: 2px;
      }
    }
  `],
})
export class RoleSwitch {}
