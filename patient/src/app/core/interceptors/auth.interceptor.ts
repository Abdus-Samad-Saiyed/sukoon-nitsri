import { Injectable } from '@angular/core';
import { HttpRequest, HttpHandler, HttpEvent, HttpInterceptor, HttpErrorResponse } from '@angular/common/http';
import { Router } from '@angular/router';
import { Observable, throwError, from, BehaviorSubject } from 'rxjs';
import { catchError, switchMap, filter, take } from 'rxjs/operators';
import { AuthService } from '../services/auth.service';
import { UserWebSocketService } from '../services/user-websocket.service';
import { TranslationService } from '../services/translation.service';
import { MaintenanceService } from '../services/maintenance.service';
import { NavController } from '@ionic/angular';
import { DeeplinkService } from '../services/deeplink.service';

let isRefreshing = false;
const refreshTokenSubject = new BehaviorSubject<string | null>(null);

const PUBLIC_ROUTE_SEGMENTS = [
  '/login',
  '/anonymous',
  '/register',
  '/forgot-password',
  '/reset-password',
  '/verify',
  '/verify-invite',
  '/confirm-presence',
  '/confirm-visibility',
  '/new-request',
  '/app-required',
  '/untrusted-instance',
  '/instance-picker',
];

@Injectable()
export class AuthInterceptor implements HttpInterceptor {
  constructor(
    private authService: AuthService,
    private userWsService: UserWebSocketService,
    private translationService: TranslationService,
    private maintenanceService: MaintenanceService,
    private navCtrl: NavController,
    private router: Router
  ) {}

  intercept(request: HttpRequest<any>, next: HttpHandler): Observable<HttpEvent<any>> {
    // On native (Capacitor) the WebView is served from https://localhost, so
    // requests to the relative '/api' base never reach the backend. Rebase any
    // root-relative URL onto the instance origin the user selected. This covers
    // every service using environment.apiUrl in one place. ApiService already
    // builds absolute URLs, so those (already starting with http) are untouched.
    const origin = DeeplinkService.getStoredApiOrigin();
    if (origin && request.url.startsWith('/')) {
      request = request.clone({ url: `${origin}${request.url}` });
    }

    const lang = this.translationService.currentLanguage();
    request = request.clone({
      setHeaders: { 'Accept-Language': lang }
    });

    const skipAuth =
      request.url.includes('/auth/token/') ||
      request.url.includes('/auth/login/') ||
      request.url.includes('/auth/logout/') ||
      request.url.includes('/auth/send-verification-code/') ||
      request.url.includes('/auth/verify/') ||
      request.url.includes('/auth/anonymous-session/') ||
      request.url.includes('/auth/registration/') ||
      request.url.includes('/auth/password/') ||
      request.url.includes('/config/') ||
      request.url.includes('/identity/');

    return from(skipAuth ? Promise.resolve(null) : this.authService.getToken()).pipe(
      switchMap(token => {
        if (token) {
          request = this.addToken(request, token);
        }
        return next.handle(request).pipe(
          catchError(error => {
            if (
              error instanceof HttpErrorResponse &&
              error.status === 503 &&
              error.error?.status === 'maintenance'
            ) {
              const retryAfterHeader = error.headers?.get('Retry-After');
              const retryAfter = retryAfterHeader ? parseInt(retryAfterHeader, 10) : 0;
              this.maintenanceService.setMaintenance(error.error?.detail, retryAfter);
              return throwError(() => error);
            }

            if (
              error instanceof HttpErrorResponse &&
              error.status === 401 &&
              error.error?.code === 'token_not_valid' &&
              !request.url.includes('/auth/token/refresh/')
            ) {
              return from(this.authService.getRefreshToken()).pipe(
                switchMap(refreshToken => {
                  if (!refreshToken) {
                    this.forceLogout();
                    return throwError(() => error);
                  }

                  if (isRefreshing) {
                    // Another refresh is already in progress, wait for it
                    return refreshTokenSubject.pipe(
                      filter((token): token is string => token !== null),
                      take(1),
                      switchMap(newToken => {
                        const retryReq = this.addToken(request, newToken);
                        return next.handle(retryReq);
                      })
                    );
                  }

                  isRefreshing = true;
                  refreshTokenSubject.next(null);

                  return this.authService.refreshToken().pipe(
                    switchMap(response => {
                      isRefreshing = false;
                      refreshTokenSubject.next(response.access);
                      const retryReq = this.addToken(request, response.access);
                      return next.handle(retryReq);
                    }),
                    catchError(refreshError => {
                      isRefreshing = false;
                      refreshTokenSubject.next(null);
                      this.forceLogout();
                      return throwError(() => refreshError);
                    })
                  );
                })
              );
            }

            if (
              error instanceof HttpErrorResponse &&
              error.status === 401 &&
              error.error?.code === 'token_not_valid'
            ) {
              this.forceLogout();
            }

            return throwError(() => error);
          })
        );
      })
    );
  }

  private addToken(request: HttpRequest<any>, token: string): HttpRequest<any> {
    return request.clone({
      setHeaders: {
        Authorization: `Bearer ${token}`
      }
    });
  }

  private isOnPublicRoute(): boolean {
    const pathname = typeof window !== 'undefined' ? window.location.pathname : '';
    const routerUrl = this.router.url || '';
    return PUBLIC_ROUTE_SEGMENTS.some(
      segment => routerUrl.startsWith(segment) || pathname.includes(segment)
    );
  }

  private forceLogout(): void {
    const keepCurrentRoute = this.isOnPublicRoute();
    this.userWsService.disconnect();
    this.authService.logout().then(() => {
      if (!keepCurrentRoute) {
        this.navCtrl.navigateRoot('/login');
      }
    });
  }
}
