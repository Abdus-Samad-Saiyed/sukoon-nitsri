// Run against a disposable tenant. This creates and closes one anonymous booking.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { checkCallClosed, checkCallUi, observeMedia } from './smoke-livekit-ui.mjs';

const { chromium, devices } = createRequire(import.meta.url)('playwright-core');
const base = process.env.SUKOON_SMOKE_URL;
const password = process.env.SUKOON_SMOKE_PASSWORD;
assert(base && password, 'Set SUKOON_SMOKE_URL and SUKOON_SMOKE_PASSWORD');
const counsellor = process.env.SUKOON_SMOKE_COUNSELLOR ?? 'counsellor-audit@example.test';
const student = process.env.SUKOON_SMOKE_STUDENT ?? 'student-audit@example.test';
const admin = process.env.SUKOON_SMOKE_ADMIN ?? 'admin@example.test';
const counsellorName = process.env.SUKOON_SMOKE_COUNSELLOR_NAME ?? 'Audit Counsellor';
const guestEmail = process.env.SUKOON_SMOKE_GUEST_COUNSELLOR;
const mobileDevice = process.env.SUKOON_SMOKE_MOBILE === '1' ? devices['Pixel 7'] : {};

async function api(path, status, { token, body } = {}) {
  const headers = { Accept: 'application/json' };
  if (token) headers.Authorization = 'Bearer ' + token;
  if (body) headers['Content-Type'] = 'application/json';
  const method = body ? 'POST' : 'GET';
  const url = new URL(path, base);
  const options = { method, headers, body: JSON.stringify(body) };
  let response = await fetch(url, options);
  if (response.status === 429 && path === '/api/auth/login/') {
    const seconds = Number(response.headers.get('Retry-After'));
    if (seconds > 0 && seconds <= 60) {
      await new Promise(resolve => setTimeout(resolve, (seconds + 1) * 1000));
      response = await fetch(url, options);
    }
  }
  assert.equal(response.status, status, method + ' ' + path);
  return response.json();
}

async function checkWebSocket(token) {
  const url = new URL('/ws/user/', base);
  url.protocol = url.protocol === 'https:' ? 'wss:' : 'ws:';
  url.searchParams.set('token', token);
  await new Promise((resolve, reject) => {
    const socket = new WebSocket(url);
    const timer = setTimeout(() => {
      socket.close();
      reject(new Error('Authenticated user WebSocket did not open'));
    }, 10000);
    socket.addEventListener('open', () => {
      clearTimeout(timer);
      socket.close();
      resolve();
    }, { once: true });
    socket.addEventListener('error', () => {
      clearTimeout(timer);
      reject(new Error('Authenticated user WebSocket failed'));
    }, { once: true });
  });
}

const liveKitScript = process.env.SUKOON_SMOKE_LIVEKIT_JS;
const browser = await chromium.launch({
  executablePath: process.env.CHROME_BIN,
  args: ['--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream'],
});
const openPage = options => browser.newPage({ ...mobileDevice, ...options });

async function connectMedia(join) {
  const page = await openPage();
  // Use our trusted local origin so Chromium exposes getUserMedia.
  await page.goto(base);
  await page.addScriptTag({ path: liveKitScript });
  await page.evaluate(async ({ url, token }) => {
    const room = new globalThis.LivekitClient.Room();
    await room.connect(url.replace(/^http/, 'ws'), token);
    globalThis.smokeRoom = room;
  }, join);
  return page;
}

async function checkMedia(studentJoin, counsellorJoin) {
  assert.equal(studentJoin.room, counsellorJoin.room);
  const [caller, listener] = await Promise.all([connectMedia(studentJoin), connectMedia(counsellorJoin)]);
  try {
    await caller.evaluate(() => globalThis.smokeRoom.localParticipant.setMicrophoneEnabled(true));
    await listener.waitForFunction(() => [...globalThis.smokeRoom.remoteParticipants.values()]
      .some(participant => [...participant.audioTrackPublications.values()]
        .some(publication => publication.isSubscribed && publication.track?.mediaStreamTrack.readyState === 'live')));
  } finally {
    await Promise.all([caller.close(), listener.close()]);
  }
}
let anonymous;
let staff;
try {
  await api('/api/health/', 200);
  const config = await api('/api/config/', 200);
  assert.equal(config.anonymous_booking_enabled, true);
  assert.equal(typeof config.enable_patient_password_login, 'boolean');
  await api('/api/reasons/', 401);
  const reasons = await api('/api/reasons/?anonymous=1', 200);
  assert.deepEqual(reasons.map(reason => reason.name).sort(), ['Call session', 'Chat session']);
  for (const reason of reasons) {
    const reasonPath = '/api/reasons/' + reason.id + '/';
    const [counsellors, slots] = await Promise.all([
      api(reasonPath + 'doctors/?anonymous=1', 200),
      api(reasonPath + 'slots/?anonymous=1', 200),
    ]);
    assert(counsellors.length && slots.length, 'Counsellors and time slots are available');
    for (const record of [...counsellors, ...slots]) {
      assert(!Object.keys(record).some(key => key.includes('email')), 'Public booking responses exclude email');
    }
  }
  const login = email => ({ email, password, portal: 'practitioner' });
  await api('/api/auth/login/', 403, { body: login(student) });
  staff = await api('/api/auth/login/', 200, { body: login(counsellor) });
  assert(staff.access);
  const studentStatus = config.enable_patient_password_login ? 200 : 403;
  const studentLogin = await api('/api/auth/login/', studentStatus, { body: { email: student, password } });
  assert.equal(Boolean(studentLogin.access), config.enable_patient_password_login);
  console.log('Health, anonymous discovery and role login policy passed');

  async function openCounsellor(email) {
    const page = await openPage();
    if (process.env.SUKOON_SMOKE_UNSUPPORTED_NOTIFICATIONS === '1') {
      await page.addInitScript(() => {
        globalThis.Notification = new Proxy(globalThis.Notification, {
          get(target, property) {
            return property === 'permission' ? 'granted' : Reflect.get(target, property);
          },
          construct() {
            throw new TypeError('Page notifications are unavailable in this browser');
          },
        });
      });
    }
    if (guestEmail) await observeMedia(page);
    await page.goto(new URL('/counsellor/', base).href);
    await page.locator('input[type=email]').fill(email);
    await page.locator('input[type=password]').fill(password);
    const loggedIn = page.waitForResponse(response => response.url().endsWith('/api/auth/login/'));
    await page.locator('button[type=submit]').click();
    const loginResult = await loggedIn;
    assert.equal(loginResult.status(), 200, 'Counsellor web login');
    await page.waitForURL(url => /\/counsellor\/(onboarding|app\/dashboard)$/.test(url.pathname));
    if (new URL(page.url()).pathname.endsWith('/onboarding')) {
      await page.locator('form.onboarding-form button[type=submit]').click();
      await page.waitForURL('**/counsellor/app/dashboard');
    }
    return { page, loginData: await loginResult.json() };
  }

  const { page: staffPage } = await openCounsellor(counsellor);
  const guest = guestEmail ? await openCounsellor(guestEmail) : undefined;

  const adminPage = await browser.newPage();
  await adminPage.goto(new URL('/en/admin/', base).href);
  await adminPage.locator('#login-form input[name=username]').fill(admin);
  await adminPage.locator('#login-form input[name=password]').fill(password);
  await adminPage.locator('#login-form button[type=submit]').click();
  await adminPage.waitForURL('**/en/admin/');
  assert.equal((await adminPage.request.get(new URL('/static/admin/css/base.css', base).href)).status(), 200);
  console.log('Counsellor and admin browser sign-in passed');

  const page = await openPage({ timezoneId: 'Asia/Kolkata', locale: 'en-IN' });
  if (guest) await observeMedia(page);
  await page.goto(base);
  for (const route of ['/student/', '/student/anonymous', '/counsellor/', '/en/admin/']) {
    assert.equal(await page.locator('a[href="' + route + '"]').count(), 1, 'Portal link ' + route);
  }
  await page.locator('a[href="/student/anonymous"]').click();
  await page.waitForURL('**/student/new-request?anonymous=1');
  await page.getByRole('button', { name: /Chat session/ }).click();
  await page.locator('.doctor-card').filter({ hasText: counsellorName }).click();
  await page.locator('.step-actions .primary-action').click();
  await page.locator('.slot-button').first().click();
  await page.locator('.step-actions .primary-action').click();
  await page.getByLabel('Display alias (optional)').fill('Sukoon Smoke');
  const booking = page.waitForResponse(response => response.url().endsWith('/api/auth/anonymous-session/'));
  await page.getByRole('button', { name: 'Start Anonymous Session' }).click();
  const result = await booking;
  assert.equal(result.status(), 201, 'Anonymous booking');
  anonymous = await result.json();
  const consultationPath = '/api/consultations/' + anonymous.consultation_id + '/';
  assert(anonymous.consultation_id && anonymous.appointment_id);
  assert.equal(anonymous.alias, 'Sukoon Smoke');
  await page.waitForURL('**/student/home?**');
  console.log('Portal to anonymous booking wizard and student home passed');

  const consultation = await api(consultationPath, 200, { token: staff.access });
  assert.equal(consultation.id, anonymous.consultation_id);
  const appointment = await api('/api/appointments/' + anonymous.appointment_id + '/', 200, { token: staff.access });
  assert.equal(appointment.id, anonymous.appointment_id);
  await api(consultationPath + 'call/', 403, { token: staff.access, body: {} });
  await api(consultationPath + 'export/pdf/', 403, { token: staff.access });
  await checkWebSocket(anonymous.access);
  const studentPath = '/api/user/consultations/' + anonymous.consultation_id + '/';
  const message = await api(studentPath + 'messages/', 201, {
    token: anonymous.access, body: { content: 'Disposable browser smoke message' },
  });
  const chat = await api(consultationPath + 'messages/', 200, { token: staff.access });
  assert((chat.results ?? chat).some(item => item.id === message.id), 'Counsellor can read the student message');
  if (guest) {
    const guestUser = guest.loginData.user;
    const guestId = guestUser?.pk ?? guestUser?.id;
    assert(guestId, 'Guest counsellor user ID');
    await checkCallUi({ page, staffPage, guestPage: guest.page, guestId, api, anonymous, staff });
  } else {
    await api(studentPath + 'call/', 200, { token: anonymous.access, body: {} });
    const join = await api(studentPath + 'join/', 200, { token: anonymous.access });
    assert(join.provider === 'livekit' && join.token && join.url && join.room, 'LiveKit join credentials');
    if (liveKitScript) {
      const counsellorJoin = await api(consultationPath + 'join/', 200, { token: staff.access });
      await checkMedia(join, counsellorJoin);
      console.log('Two LiveKit clients connected and subscribed to a synthetic microphone track');
    }
  }
  const closed = await api(consultationPath + 'close/', 200, { token: staff.access, body: {} });
  assert.equal(closed.purged, true);
  await api(consultationPath, 404, { token: staff.access });
  await api('/api/appointments/' + anonymous.appointment_id + '/', 404, { token: staff.access });
  await api('/api/messages/' + message.id + '/', 404, { token: staff.access });
  anonymous = undefined;
  if (guest) await checkCallClosed([page, staffPage, guest.page]);
  console.log('Counsellor consultation and appointment access, WebSocket, LiveKit and anonymous purge passed');
} finally {
  if (anonymous && staff) {
    const path = '/api/consultations/' + anonymous.consultation_id + '/close/';
    await api(path, 200, { token: staff.access, body: {} })
      .catch(() => console.error('Smoke cleanup failed for the disposable booking'));
  }
  await browser.close();
}
