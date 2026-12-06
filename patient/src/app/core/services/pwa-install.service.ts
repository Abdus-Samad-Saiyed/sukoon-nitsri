import { Injectable, computed, signal } from '@angular/core';
import { Capacitor } from '@capacitor/core';

interface BeforeInstallPromptEvent extends Event {
  prompt(): Promise<void>;
  userChoice: Promise<{ outcome: 'accepted' | 'dismissed'; platform: string }>;
}

const DISMISS_STORAGE_KEY = 'sukoon_student_pwa_dismissed_at';
const DISMISS_TTL_MS = 3 * 24 * 60 * 60 * 1000;

@Injectable({
  providedIn: 'root',
})
export class PwaInstallService {
  private deferredPrompt = signal<BeforeInstallPromptEvent | null>(null);
  readonly isInstalled = signal(false);
  readonly isDismissed = signal(false);
  readonly showManualGuide = signal(false);
  readonly isIos = signal(false);

  readonly canNativeInstall = computed(() => this.deferredPrompt() !== null);

  readonly showPrompt = computed(
    () => !this.isInstalled() && !this.isDismissed()
  );

  constructor() {
    if (typeof window === 'undefined') {
      return;
    }

    this.isInstalled.set(this.detectInstalled());
    this.isIos.set(this.detectIos());
    this.isDismissed.set(this.readDismissed());

    const win = window as unknown as {
      __deferredInstallPrompt?: BeforeInstallPromptEvent | null;
    };
    if (win.__deferredInstallPrompt) {
      this.deferredPrompt.set(win.__deferredInstallPrompt);
    }

    window.addEventListener('beforeinstallprompt', (event: Event) => {
      event.preventDefault();
      const promptEvent = event as BeforeInstallPromptEvent;
      win.__deferredInstallPrompt = promptEvent;
      this.deferredPrompt.set(promptEvent);
    });

    window.addEventListener('appinstalled', () => {
      win.__deferredInstallPrompt = null;
      this.deferredPrompt.set(null);
      this.isInstalled.set(true);
      this.showManualGuide.set(false);
    });
  }

  async promptInstall(): Promise<void> {
    const promptEvent = this.deferredPrompt();
    if (!promptEvent) {
      this.showManualGuide.update((v) => !v);
      return;
    }

    try {
      await promptEvent.prompt();
      const choice = await promptEvent.userChoice;
      if (choice.outcome === 'accepted') {
        this.isInstalled.set(true);
      }
    } catch {
      this.showManualGuide.set(true);
    } finally {
      const win = window as unknown as {
        __deferredInstallPrompt?: BeforeInstallPromptEvent | null;
      };
      win.__deferredInstallPrompt = null;
      this.deferredPrompt.set(null);
    }
  }

  dismiss(): void {
    this.isDismissed.set(true);
    this.showManualGuide.set(false);
    try {
      localStorage.setItem(DISMISS_STORAGE_KEY, String(Date.now()));
    } catch {
      // Ignore storage failures in private browsing
    }
  }

  reopen(): void {
    this.isDismissed.set(false);
    try {
      localStorage.removeItem(DISMISS_STORAGE_KEY);
    } catch {
      // Ignore storage failures
    }
  }

  private detectInstalled(): boolean {
    if (Capacitor.isNativePlatform()) {
      return true;
    }
    const nav = navigator as Navigator & { standalone?: boolean };
    return (
      nav.standalone === true ||
      window.matchMedia('(display-mode: standalone)').matches ||
      window.matchMedia('(display-mode: window-controls-overlay)').matches
    );
  }

  private detectIos(): boolean {
    const ua = navigator.userAgent || '';
    const isAppleMobile = /iPad|iPhone|iPod/.test(ua);
    const isIpadOs =
      navigator.platform === 'MacIntel' && (navigator.maxTouchPoints || 0) > 1;
    return isAppleMobile || isIpadOs;
  }

  private readDismissed(): boolean {
    try {
      const raw = localStorage.getItem(DISMISS_STORAGE_KEY);
      if (!raw) return false;
      const dismissedAt = Number(raw);
      return Number.isFinite(dismissedAt) && Date.now() - dismissedAt < DISMISS_TTL_MS;
    } catch {
      return false;
    }
  }
}
