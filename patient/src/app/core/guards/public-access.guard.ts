import { Injectable } from '@angular/core';
import { CanActivate, ActivatedRouteSnapshot, Router, RouterStateSnapshot, UrlTree } from '@angular/router';
import { firstValueFrom } from 'rxjs';
import { AuthService } from '../services/auth.service';

@Injectable({
  providedIn: 'root'
})
export class PublicAccessGuard implements CanActivate {
  constructor(
    private authService: AuthService,
    private router: Router
  ) {}

  async canActivate(
    route: ActivatedRouteSnapshot,
    state: RouterStateSnapshot
  ): Promise<boolean | UrlTree> {
    const config = await firstValueFrom(this.authService.getConfig());

    if (config?.public_organisations) {
      return true;
    }

    await this.authService.authReady;
    if (this.authService.isAuthenticatedValue) {
      return true;
    }

    const target = route.queryParams['auth'] ? '/verify-invite' : '/login';
    return this.router.createUrlTree([target], { queryParams: route.queryParams });
  }
}