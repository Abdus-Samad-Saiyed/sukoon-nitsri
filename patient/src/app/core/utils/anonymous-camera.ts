import { AlertController } from '@ionic/angular/standalone';

/**
 * Warn anonymous callers before enabling their camera so they never expose
 * their identity unintentionally.
 */
export async function confirmAnonymousCamera(
  alertCtrl: AlertController
): Promise<boolean> {
  return new Promise<boolean>((resolve) => {
    let settled = false;
    const done = (value: boolean) => {
      if (!settled) {
        settled = true;
        resolve(value);
      }
    };

    void alertCtrl
      .create({
        backdropDismiss: false,
        header: 'You are anonymous right now',
        message:
          'Opening your camera could reveal your face or surroundings and violate your anonymity. Do you still want to turn your camera on?',
        buttons: [
          {
            text: 'Keep Camera Off',
            role: 'cancel',
            handler: () => done(false),
          },
          {
            text: 'Turn Camera On',
            handler: () => done(true),
          },
        ],
      })
      .then((alert) => alert.present())
      .catch(() => done(false));
  });
}
