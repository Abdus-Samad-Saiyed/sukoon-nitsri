// Use a disposable tenant with a seeded counsellor and a working LiveKit endpoint.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { observeMedia } from './smoke-livekit-ui.mjs';

const { chromium, devices } = createRequire(import.meta.url)('playwright-core');
const base = process.env.SUKOON_SMOKE_URL;
const password = process.env.SUKOON_SMOKE_PASSWORD;
assert(base && password, 'Set SUKOON_SMOKE_URL and SUKOON_SMOKE_PASSWORD');
const counsellor = process.env.SUKOON_SMOKE_COUNSELLOR ?? 'aarav.mehta@nitsri.ac.in';
const cameraFile = process.env.SUKOON_SMOKE_CAMERA_FILE;
const bandwidthHelper = process.env.SUKOON_SMOKE_BANDWIDTH_HELPER;
const testCamera = process.env.SUKOON_SMOKE_BANDWIDTH_CAMERA;
assert(!testCamera || (bandwidthHelper && ['student', 'counsellor'].includes(testCamera)),
  'SUKOON_SMOKE_BANDWIDTH_CAMERA requires a bandwidth helper and is student or counsellor');
const args = ['--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream'];
if (cameraFile) args.push(`--use-file-for-fake-video-capture=${cameraFile}`);
const browser = await chromium.launch({ executablePath: process.env.CHROME_BIN, args });
let student;
let session;

async function openPage(options) {
  const page = await browser.newPage(options);
  await observeMedia(page);
  await page.addInitScript(() => localStorage.setItem('sukoon_video_quality', '1440p60'));
  return page;
}

async function staffLogin(page) {
  await page.goto(`${base}/counsellor/`);
  await page.locator('input[type=email]').fill(counsellor);
  await page.locator('input[type=password]').fill(password);
  await page.locator('button[type=submit]').click();
  await page.waitForURL(/\/counsellor\/(onboarding|app\/dashboard)$/);
  if (page.url().endsWith('/onboarding')) {
    await page.locator('form.onboarding-form button[type=submit]').click();
    await page.waitForURL('**/counsellor/app/dashboard');
  }
}

async function videoStats(page) {
  return page.evaluate(async () => {
    const streams = [];
    for (const peer of globalThis.smokePeers) {
      if (peer.connectionState !== 'connected') continue;
      const stats = await peer.getStats();
      for (const item of stats.values()) {
        if (!['inbound-rtp', 'outbound-rtp'].includes(item.type) || item.kind !== 'video') continue;
        const transport = stats.get(item.transportId);
        const pair = stats.get(transport?.selectedCandidatePairId);
        const local = stats.get(pair?.localCandidateId);
        const remote = stats.get(pair?.remoteCandidateId);
        streams.push({
          id: item.id,
          direction: item.type,
          rid: item.rid,
          width: item.frameWidth,
          height: item.frameHeight,
          frames: item.framesDecoded ?? item.framesEncoded,
          bytes: item.bytesReceived ?? item.bytesSent,
          at: item.timestamp,
          limit: item.qualityLimitationReason,
          estimate: pair?.availableOutgoingBitrate,
          rtt: pair?.currentRoundTripTime,
          ice: pair && { local: local?.candidateType, remote: remote?.candidateType,
            protocol: local?.relayProtocol ?? remote?.protocol },
        });
      }
    }
    return streams;
  });
}

async function measure(pages, {
  require1440p60 = process.env.SUKOON_SMOKE_REQUIRE_1440P60 === '1',
  requireFlow = true,
  label = '1440p60 preference',
  warmupMs = Number(process.env.SUKOON_SMOKE_MEDIA_WARMUP_MS ?? 0),
} = {}) {
  const labels = ['Student', 'Counsellor'];
  if (warmupMs > 0) await new Promise(resolve => setTimeout(resolve, warmupMs));
  const first = await Promise.all(pages.map(videoStats));
  await new Promise(resolve => setTimeout(resolve, 5000));
  const last = await Promise.all(pages.map(videoStats));
  const belowTarget = [];
  const samples = [];
  for (const [index, streams] of last.entries()) {
    const measured = streams.flatMap(stream => {
      const before = first[index].find(item => item.id === stream.id);
      if (!before || !stream.width || stream.frames <= before.frames || stream.at <= before.at) return [];
      const seconds = (stream.at - before.at) / 1000;
      return [{
        direction: stream.direction, rid: stream.rid, resolution: `${stream.width}x${stream.height}`,
        shortSide: Math.min(stream.width, stream.height),
        fps: Math.round((stream.frames - before.frames) / seconds * 10) / 10,
        kbps: Math.round((stream.bytes - before.bytes) * 8 / seconds / 1000),
        limit: stream.limit, estimateKbps: stream.estimate === undefined ? undefined : Math.round(stream.estimate / 1000),
        rttMs: stream.rtt === undefined ? undefined : Math.round(stream.rtt * 1000), ice: stream.ice,
      }];
    });
    if (requireFlow) {
      for (const direction of ['inbound-rtp', 'outbound-rtp']) {
        assert(measured.some(stream => stream.direction === direction), `${labels[index]} ${direction} video flowed`);
      }
    }
    samples.push(measured);
    console.log(`${labels[index]} ${label}, five-second RTP sample ${JSON.stringify(measured)}`);
    const capture = await pages[index].evaluate(() => {
      const settings = document.querySelector('.video-grid .local-tile video')?.srcObject?.getVideoTracks()[0]?.getSettings();
      return settings && { width: settings.width, height: settings.height, fps: settings.frameRate };
    });
    if (capture) console.log(`${labels[index]} camera capture ${JSON.stringify(capture)}`);
    if (require1440p60) {
      for (const direction of ['inbound-rtp', 'outbound-rtp']) {
        if (!measured.some(stream => stream.direction === direction &&
          ['2560x1440', '1440x2560'].includes(stream.resolution) && stream.fps >= 55)) {
          belowTarget.push(`${labels[index]} ${direction}`);
        }
      }
    }
  }
  assert.equal(belowTarget.length, 0, `Streams below 1440p at 55 fps: ${belowTarget.join(', ')}`);
  return samples;
}

async function verifyBandwidthAdaptation(pages) {
  // The caller provides a helper that shapes only the disposable test call's media path.
  const requiredDirections = [[], []];
  for (const [sender, name] of ['student', 'counsellor'].entries()) {
    if (testCamera && testCamera !== name) continue;
    requiredDirections[sender].push('outbound-rtp');
    requiredDirections[1 - sender].push('inbound-rtp');
  }
  const waitForVideo = async (label, accepts) => {
    for (let attempt = 0; attempt < 15; attempt++) {
      const samples = await measure(pages, { label, warmupMs: 0, require1440p60: false, requireFlow: false });
      if (samples.every((streams, index) => requiredDirections[index].every(direction =>
        streams.some(stream => stream.direction === direction && accepts(stream))))) return;
    }
    assert.fail(`${label} did not reach the expected resolution and frame rate`);
  };
  const at1440p = stream => stream.shortSide === 1440 && stream.fps >= 30;
  await waitForVideo('Before bandwidth limit', at1440p);
  try {
    execFileSync(bandwidthHelper, ['constrain']);
    await waitForVideo('Bandwidth constrained', stream => stream.shortSide <= 1080 && stream.fps >= 24);
  } finally {
    execFileSync(bandwidthHelper, ['restore']);
  }
  await waitForVideo('Bandwidth restored', at1440p);
  console.log(`${testCamera ?? 'Both cameras'} lowered resolution to preserve motion and recovered to 1440p in the same call.`);
}

try {
  const staff = await openPage();
  await staffLogin(staff);
  student = await openPage({ ...devices['Pixel 7'], colorScheme: 'dark', timezoneId: 'Asia/Kolkata' });
  await student.goto(`${base}/student/new-request?anonymous=1`);
  await student.getByRole('button', { name: /Join Walk-In Queue/ }).first().click();
  await student.getByRole('button', { name: /Call session/ }).click();
  const alias = student.getByLabel('Display alias (optional)');
  await alias.fill('Disposable call audit');
  assert(await alias.evaluate(el => el.offsetHeight >= 44 && el.offsetWidth > 240));
  assert(await student.getByText('Leave blank for an auto-generated alias.', { exact: true }).isVisible());
  const booked = student.waitForResponse(r => r.url().endsWith('/api/auth/anonymous-session/') && r.status() === 201);
  await student.getByRole('button', { name: 'Start Anonymous Session' }).click();
  session = await (await booked).json();
  await student.waitForURL('**/student/home?**');
  const claimed = staff.waitForResponse(r => r.url().endsWith('/api/consultations/claim-next/') && r.status() === 200);
  await staff.getByRole('button', { name: 'Accept Next', exact: true }).click();
  assert.equal((await (await claimed).json()).id, session.consultation_id);
  const join = student.locator('.queue-turn-banner .queue-turn-join');
  await join.waitFor({ state: 'attached' });
  const joinStyle = await join.evaluate(el => ({
    className: el.className,
    minHeight: getComputedStyle(el).minHeight,
    radius: getComputedStyle(el).borderTopLeftRadius,
  }));
  assert(parseFloat(joinStyle.minHeight) >= 44 && joinStyle.radius !== '0px', JSON.stringify(joinStyle));
  if (!new URL(student.url()).pathname.endsWith('/video')) {
    await student.locator('ion-alert').getByRole('button', { name: 'Join Call Now', exact: true }).click();
  }
  await Promise.all([student, staff].map(page => page.locator('app-pre-join-lobby').getByRole('button', { name: 'Join Audio-Only', exact: true }).click()));
  const pages = [student, staff];
  const cameraPages = testCamera === 'student' ? [student] : testCamera === 'counsellor' ? [staff] : pages;
  await Promise.all(cameraPages.map(async page => {
    const camera = page.locator('.controls-bar').getByRole('button', { name: 'Camera', exact: true });
    await camera.waitFor();
    if (await camera.getAttribute('aria-pressed') !== 'false') return;
    await camera.click();
    if (page === student) await page.getByRole('button', { name: 'Turn Camera On', exact: true }).click();
  }));
  await Promise.all(pages.filter(page => !testCamera || !cameraPages.includes(page)).map(page => page.waitForFunction(() =>
    [...document.querySelectorAll('.video-grid video[id^="video-"]')].some(video => video.videoWidth > 0))));
  if (bandwidthHelper) {
    await verifyBandwidthAdaptation([student, staff]);
  } else {
    await measure([student, staff]);
  }

  if (process.env.SUKOON_SMOKE_SWITCH_QUALITY === '1') {
    const quality = staff.getByRole('button', { name: 'Video quality', exact: true });
    await quality.click();
    await staff.getByRole('button', { name: /^720p30/ }).click();
    await student.waitForFunction(() => [...document.querySelectorAll('.video-grid video[id^="video-"]')]
      .some(video => video.videoWidth > 0 && video.videoWidth <= 1280 && video.videoHeight <= 720));
    await quality.click();
    await staff.getByRole('button', { name: /^1440p60/ }).click();
    await student.waitForFunction(() => [...document.querySelectorAll('.video-grid video[id^="video-"]')]
      .some(video => video.videoWidth === 2560 && video.videoHeight === 1440));
    console.log('Counsellor switched to 720p and back to 1440p during the call.');
    await measure([student, staff], { require1440p60: false });
  }

  const missedEvent = await openPage();
  await missedEvent.routeWebSocket(/\/ws\/user\//, socket => {
    const server = socket.connectToServer();
    server.onMessage(message => {
      const event = typeof message === 'string' ? JSON.parse(message) : null;
      if (event?.event !== 'consultation' || event.state !== 'deleted') socket.send(message);
    });
  });
  await staffLogin(missedEvent);
  await missedEvent.goto(`${base}/counsellor/app/consultations/${session.consultation_id}`);
  const staleEnd = missedEvent.getByRole('button', { name: 'End Session', exact: true });
  await staleEnd.waitFor();

  const headers = { Authorization: `Bearer ${session.access}` };
  assert.equal((await student.request.post(`${base}/api/auth/logout/`, { headers })).status(), 200);
  session = undefined;
  await staff.waitForURL('**/counsellor/app/consultations');
  await staff.getByText('This anonymous session has ended.', { exact: true }).waitFor();
  await staleEnd.click();
  const staleClose = missedEvent.waitForResponse(r => r.url().endsWith('/close/') && r.request().method() === 'POST');
  await missedEvent.locator('.close-consultation-modal-footer').getByRole('button', { name: 'Close', exact: true }).click();
  assert.equal((await staleClose).status(), 404);
  await missedEvent.waitForURL('**/counsellor/app/consultations');
  await missedEvent.getByText('This anonymous session has ended.', { exact: true }).waitFor();
  await Promise.all([student, staff].map(page => page.waitForFunction(() =>
    !globalThis.smokePeers.some(peer => peer.connectionState === 'connected'))));

  for (const [path, mime] of [
    ['/counsellor/audio/ringtone.mp3', 'audio/'],
    ['/student/assets/icons/icon-192x192.png', 'image/png'],
    ['/student/assets/icons/icon-72x72.png', 'image/png'],
  ]) {
    const response = await staff.request.get(base + path);
    assert.equal(response.status(), 200);
    assert(response.headers()['content-type'].startsWith(mime));
  }
  console.log('Mobile alias and join controls, session deletion, stale close, disconnect, and mounted assets passed.');
} finally {
  if (session) {
    await student.request.post(`${base}/api/auth/logout/`, { headers: { Authorization: `Bearer ${session.access}` } });
  }
  await browser.close();
}
