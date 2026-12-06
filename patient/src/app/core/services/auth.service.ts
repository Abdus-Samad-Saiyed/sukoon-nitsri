import { Injectable, inject } from '@angular/core';
import { HttpClient } from '@angular/common/http';
import { BehaviorSubject, Observable, firstValueFrom, from, switchMap, tap, shareReplay, catchError, of } from 'rxjs';
import { environment } from '../../../environments/environment';
import {
  User,
  LoginRequest,
  LoginResponse,
  RegisterRequest,
  MagicLinkRequest,
  MagicLinkVerify,
  TokenAuthRequest,
  TokenAuthResponse,
  AnonymousSessionRequest,
  AnonymousSessionResponse,
  AnonymousSessionMeta,
} from '../models/user.model';
import { StorageService } from './storage.service';
import { TranslationService } from './translation.service';
import { PendingActionService } from './pending-action.service';

const ANON_SESSION_BOUND_KEY = 'sukoon_anon_session_bound';
const ACCESS_TOKEN_KEY = 'access_token';
const REFRESH_TOKEN_KEY = 'refresh_token';
const ANON_META_KEY = 'sukoon_anon_meta';

@Injectable({
  providedIn: 'root'
})
export class AuthService {
  // Relative base ('/api' in prod). AuthInterceptor rebases root-relative URLs
  // onto the selected instance origin, so native builds reach the right backend.
  private apiUrl = environment.apiUrl;
  private currentUserSubject = new BehaviorSubject<User | null>(null);
  public currentUser$ = this.currentUserSubject.asObservable();
  private isAuthenticatedSubject = new BehaviorSubject<boolean>(false);
  public isAuthenticated$ = this.isAuthenticatedSubject.asObservable();
  public authReady: Promise<void>;
  private translationService = inject(TranslationService);
  private pendingActionService = inject(PendingActionService);

  constructor(
    private http: HttpClient,
    private storage: StorageService
  ) {
    this.authReady = this.checkAuthStatus();
  }

  private isSessionBoundAnonymous(): boolean {
    try {
      return typeof sessionStorage !== 'undefined' && sessionStorage.getItem(ANON_SESSION_BOUND_KEY) === '1';
    } catch {
      return false;
    }
  }

  private setSessionBoundAnonymous(enabled: boolean): void {
    try {
      if (typeof sessionStorage === 'undefined') return;
      if (enabled) {
        sessionStorage.setItem(ANON_SESSION_BOUND_KEY, '1');
      } else {
        sessionStorage.removeItem(ANON_SESSION_BOUND_KEY);
        sessionStorage.removeItem(ACCESS_TOKEN_KEY);
        sessionStorage.removeItem(REFRESH_TOKEN_KEY);
        sessionStorage.removeItem(ANON_META_KEY);
      }
    } catch {
      // Ignore storage access errors in constrained WebViews
    }
  }

  private async clearPersistentCredentials(): Promise<void> {
    await this.storage.remove(ACCESS_TOKEN_KEY);
    await this.storage.remove(REFRESH_TOKEN_KEY);
    await this.storage.remove(ANON_META_KEY);
  }

  private async checkAuthStatus(): Promise<void> {
    const token = await this.getToken();
    if (token) {
      this.isAuthenticatedSubject.next(true);
      try {
        const user = await firstValueFrom(this.getCurrentUser());
        // Never allow an old persistent anonymous token to survive across browser sessions
        if (user?.temporary && !this.isSessionBoundAnonymous()) {
          await this.clearAllTokens();
        }
      } catch {
        await this.clearAllTokens();
      }
    } else {
      // Ensure stale anonymous metadata cannot linger in persistent storage
      await this.storage.remove(ANON_META_KEY);
    }
  }

  private async clearAllTokens(): Promise<void> {
    this.setSessionBoundAnonymous(false);
    await this.clearPersistentCredentials();
    this.currentUserSubject.next(null);
    this.isAuthenticatedSubject.next(false);
  }

  login(credentials: LoginRequest): Observable<LoginResponse> {
    return this.http.post<LoginResponse>(`${this.apiUrl}/auth/login/`, credentials)
      .pipe(
        switchMap(async (response) => {
          if (response.access) {
            this.setSessionBoundAnonymous(false);
            await this.storage.set(ACCESS_TOKEN_KEY, response.access);
            await this.storage.set(REFRESH_TOKEN_KEY, response.refresh);
            this.isAuthenticatedSubject.next(true);
            await firstValueFrom(this.getCurrentUser());
          }
          return response;
        })
      );
  }

  register(data: RegisterRequest): Observable<any> {
    return this.http.post(`${this.apiUrl}/auth/registration/`, data);
  }

  private configCache$: Observable<any> | null = null;
  private configData: any = null;

  getConfig(): Observable<any> {
    if (!this.configCache$) {
      this.configCache$ = this.http.get(`${this.apiUrl}/config/`).pipe(
        tap(config => this.configData = config),
        catchError(() => of(null)),
        shareReplay(1)
      );
    }
    return this.configCache$;
  }

  getConfigSnapshot(): any {
    return this.configData;
  }

  invalidateConfigCache(): void {
    this.configCache$ = null;
    this.configData = null;
  }

  /**
   * Preload config before app renders.
   * Called via APP_INITIALIZER.
   */
  initConfig(): Promise<any> {
    return firstValueFrom(this.getConfig());
  }

  /** Claim an account with the code sent to it; signs the caller in. */
  verifyAccountCode(data: { identifier: string; code: string }): Observable<TokenAuthResponse> {
    return this.http.post<TokenAuthResponse>(`${this.apiUrl}/auth/verify/`, data)
      .pipe(switchMap(response => this.storeTokens(response)));
  }

  resendVerificationCode(identifier: string): Observable<{ detail: string }> {
    return this.http.post<{ detail: string }>(
      `${this.apiUrl}/auth/verify/resend/`, { identifier }
    );
  }

  forgotPassword(data: { email: string }): Observable<any> {
    return this.http.post(`${this.apiUrl}/auth/password/reset/`, data);
  }

  resetPasswordConfirm(data: {
    uid: string;
    token: string;
    new_password1: string;
    new_password2: string;
  }): Observable<{ detail: string }> {
    return this.http.post<{ detail: string }>(`${this.apiUrl}/auth/password/reset/confirm/`, data);
  }

  sendVerificationCode(identifier: string): Observable<{ detail: string; auth_token: string }> {
    return this.http.post<{ detail: string; auth_token: string }>(
      `${this.apiUrl}/auth/send-verification-code/`, { identifier }
    );
  }

  loginWithToken(data: TokenAuthRequest): Observable<TokenAuthResponse> {
    return this.http.post<TokenAuthResponse>(`${this.apiUrl}/auth/token/`, data)
      .pipe(switchMap(response => this.storeTokens(response)));
  }

  startAnonymousSession(data: AnonymousSessionRequest): Observable<AnonymousSessionResponse> {
    return this.http.post<AnonymousSessionResponse>(`${this.apiUrl}/auth/anonymous-session/`, data)
      .pipe(
        switchMap(async (response) => {
          await this.storeTokens(response, true);
          await this.saveAnonymousSessionMeta({
            alias: response.alias,
            access_url: response.access_url,
            expires_at: response.expires_at,
            consultation_id: response.consultation_id,
            appointment_id: response.appointment_id,
          });
          return response;
        })
      );
  }

  async saveAnonymousSessionMeta(meta: AnonymousSessionMeta): Promise<void> {
    try {
      if (typeof sessionStorage !== 'undefined') {
        sessionStorage.setItem(ANON_META_KEY, JSON.stringify(meta));
      }
    } catch {
      // Ignore storage access errors
    }
    await this.storage.remove(ANON_META_KEY);
  }

  async getAnonymousSessionMeta(): Promise<AnonymousSessionMeta | null> {
    if (!this.isSessionBoundAnonymous()) {
      return null;
    }
    try {
      if (typeof sessionStorage !== 'undefined') {
        const raw = sessionStorage.getItem(ANON_META_KEY);
        if (raw) {
          return JSON.parse(raw) as AnonymousSessionMeta;
        }
      }
    } catch {
      return null;
    }
    return null;
  }

  /** Persist the tokens of any endpoint that signs the caller in. */
  private async storeTokens(
    response: TokenAuthResponse,
    sessionBound = false
  ): Promise<TokenAuthResponse> {
    if (response.access && response.refresh) {
      if (sessionBound) {
        this.setSessionBoundAnonymous(true);
        sessionStorage.setItem(ACCESS_TOKEN_KEY, response.access);
        sessionStorage.setItem(REFRESH_TOKEN_KEY, response.refresh);
        await this.clearPersistentCredentials();
      } else {
        this.setSessionBoundAnonymous(false);
        await this.storage.set(ACCESS_TOKEN_KEY, response.access);
        await this.storage.set(REFRESH_TOKEN_KEY, response.refresh);
      }
      this.isAuthenticatedSubject.next(true);
      const user = await firstValueFrom(this.getCurrentUser());
      // Any temporary account signed in via one-time link must also remain session-bound
      if (user?.temporary && !sessionBound && typeof sessionStorage !== 'undefined') {
        this.setSessionBoundAnonymous(true);
        sessionStorage.setItem(ACCESS_TOKEN_KEY, response.access);
        sessionStorage.setItem(REFRESH_TOKEN_KEY, response.refresh);
        await this.clearPersistentCredentials();
      }
    }
    return response;
  }

  getCurrentUser(): Observable<User> {
    return this.http.get<User>(`${this.apiUrl}/auth/user/`)
      .pipe(
        tap(user => {
          this.currentUserSubject.next(user);
          if (user.preferred_language) {
            this.translationService.setLanguage(user.preferred_language);
          }
        })
      );
  }

  uploadProfilePicture(file: File): Observable<User> {
    const formData = new FormData();
    formData.append('picture', file);
    return this.http.patch<User>(`${this.apiUrl}/auth/user/`, formData)
      .pipe(
        tap(user => this.currentUserSubject.next(user))
      );
  }

  updateProfile(data: Partial<User>): Observable<User> {
    return this.http.patch<User>(`${this.apiUrl}/auth/user/`, data)
      .pipe(
        tap(user => this.currentUserSubject.next(user))
      );
  }

  /** Set a password on the signed-in account (no old password required). */
  setPassword(password: string): Observable<{ detail: string }> {
    return this.http.post<{ detail: string }>(
      `${this.apiUrl}/auth/password/change/`,
      { new_password1: password, new_password2: password }
    );
  }

  get currentUserValue(): User | null {
    return this.currentUserSubject.value;
  }

  get isAuthenticatedValue(): boolean {
    return this.isAuthenticatedSubject.value;
  }

  async logout() {
    // A link followed but never opened must not resurface at the next login.
    this.pendingActionService.clear();
    const accessToken = await this.getToken();
    const refreshToken = await this.getRefreshToken();
    const wasAnonymous = !!this.currentUserValue?.temporary;

    if (refreshToken || (wasAnonymous && accessToken)) {
      try {
        await firstValueFrom(
          this.http.post(
            `${this.apiUrl}/auth/logout/`,
            refreshToken ? { refresh: refreshToken } : {},
            accessToken ? { headers: { Authorization: `Bearer ${accessToken}` } } : {},
          )
        );
      } catch {
        // Ignore errors, we're logging out anyway
      }
    }

    this.setSessionBoundAnonymous(false);
    await this.storage.clear();
    this.currentUserSubject.next(null);
    this.isAuthenticatedSubject.next(false);
  }

  async getToken(): Promise<string | null> {
    if (this.isSessionBoundAnonymous()) {
      return sessionStorage.getItem(ACCESS_TOKEN_KEY);
    }
    return await this.storage.get(ACCESS_TOKEN_KEY);
  }

  async getRefreshToken(): Promise<string | null> {
    if (this.isSessionBoundAnonymous()) {
      return sessionStorage.getItem(REFRESH_TOKEN_KEY);
    }
    return await this.storage.get(REFRESH_TOKEN_KEY);
  }

  refreshToken(): Observable<{ access: string }> {
    const isAnonSession = this.isSessionBoundAnonymous();
    return from(this.getRefreshToken()).pipe(
      switchMap(refresh => {
        if (!refresh) {
          throw new Error('No refresh token available');
        }
        return this.http.post<{ access: string }>(`${this.apiUrl}/auth/token/refresh/`, { refresh });
      }),
      switchMap(async (response) => {
        if (response.access) {
          if (isAnonSession && typeof sessionStorage !== 'undefined') {
            sessionStorage.setItem(ACCESS_TOKEN_KEY, response.access);
          } else {
            await this.storage.set(ACCESS_TOKEN_KEY, response.access);
          }
        }
        return response;
      })
    );
  }
}
