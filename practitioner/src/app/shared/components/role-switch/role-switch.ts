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
      font-size: 13px;
      font-weight: 500;
      color: var(--slate-600);
      text-decoration: none;
      padding: 6px 12px;
      border-radius: 8px;
      transition: color 0.16s ease, background-color 0.16s ease;

      &:hover {
        color: var(--primary-700);
        background: var(--primary-50);
      }

      &:focus-visible {
        outline: 2px solid var(--primary-700);
        outline-offset: 2px;
      }
    }
  `],
})
export class RoleSwitch {}
