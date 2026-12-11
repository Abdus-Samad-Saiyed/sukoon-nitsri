import assert from 'node:assert/strict';

// Observe the peer connections created by the shipped apps. This does not
// load a second LiveKit SDK or alter the app's connection options.
export async function observeMedia(page) {
  await page.addInitScript(() => {
    globalThis.smokePeers = [];
    globalThis.RTCPeerConnection = new Proxy(globalThis.RTCPeerConnection, {
      construct(target, args, newTarget) {
        const connection = Reflect.construct(target, args, newTarget);
        globalThis.smokePeers.push(connection);
        return connection;
      },
    });
  });
}

async function mediaStats(page) {
  return page.evaluate(async () => {
    const inbound = {};
    const outbound = {};
    const protocols = new Set();
    const live = globalThis.smokePeers.filter(peer => peer.connectionState === 'connected');
    for (const peer of live) {
      const stats = await peer.getStats();
      for (const item of stats.values()) {
        if (item.type === 'transport' && item.selectedCandidatePairId) {
          const pair = stats.get(item.selectedCandidatePairId);
          const local = stats.get(pair?.localCandidateId);
          const remote = stats.get(pair?.remoteCandidateId);
          if (local?.candidateType === 'relay' && local.relayProtocol) {
            protocols.add(`turn-${local.relayProtocol}`);
          } else if (remote) {
            protocols.add(remote.protocol);
          }
        }
        if (item.type === 'inbound-rtp') {
          inbound[item.id] = { kind: item.kind, packets: item.packetsReceived, frames: item.framesDecoded ?? 0 };
        }
        if (item.type === 'outbound-rtp') {
          outbound[item.id] = { kind: item.kind, packets: item.packetsSent, frames: item.framesEncoded ?? 0 };
        }
      }
    }
    return { inbound, outbound, protocols: [...protocols] };
  });
}

async function verifyMedia(pages, stage, { withVideo = true } = {}) {
  await Promise.all(pages.map(page => page.waitForFunction(({ expected, withVideo }) => {
    const audio = [...document.querySelectorAll('.video-grid audio')].filter(el =>
      !el.paused && !el.muted && el.srcObject?.getAudioTracks().some(track => track.readyState === 'live'));
    const video = [...document.querySelectorAll('.video-grid video[id^="video-"]')].filter(el =>
      el.srcObject?.getVideoTracks().some(track => track.readyState === 'live') && el.videoWidth > 0);
    return audio.length === expected && video.length === (withVideo ? expected : 0);
  }, { expected: pages.length - 1, withVideo }, { timeout: 25000 })));

  const first = await Promise.all(pages.map(mediaStats));
  const deadline = Date.now() + 12000;
  let failures;
  do {
    await new Promise(resolve => setTimeout(resolve, 1500));
    const last = await Promise.all(pages.map(mediaStats));
    failures = [];
    for (const [index, now] of last.entries()) {
      for (const side of ['inbound', 'outbound']) {
        const previous = first[index][side];
        for (const kind of ['audio', 'video']) {
          const flowing = Object.entries(now[side]).filter(([id, stats]) => {
            const before = previous[id];
            return stats.kind === kind && stats.packets > (before?.packets ?? 0) &&
              (kind === 'audio' || stats.frames > (before?.frames ?? 0));
          });
          const label = `client ${index + 1} ${side} ${kind}`;
          if (kind === 'video' && !withVideo) {
            assert.equal(flowing.length, 0, `${stage}: ${label}`);
          } else {
            const minimum = side === 'inbound' ? pages.length - 1 : 1;
            if (flowing.length < minimum) failures.push(`${label} ${flowing.length}/${minimum}`);
          }
        }
      }
    }
    if (failures.length === 0) {
      const media = withVideo ? 'audio packets and video frames' : 'audio only';
      const expectedTransport = process.env.SUKOON_SMOKE_MEDIA_PATH;
      if (expectedTransport) {
        for (const stats of last) {
          assert.deepEqual(stats.protocols, [expectedTransport], `${stage}: selected ICE transport`);
        }
      }
      console.log(`${stage}: ${pages.length} clients sent and received ${media}. ICE: ${last.map(s => s.protocols.join('+')).join(', ')}`);
      return;
    }
  } while (Date.now() < deadline);
  assert.fail(`${stage}: ${failures.join(', ')}`);
}

export async function checkCallUi({ page, staffPage, guestPage, guestId, api, anonymous, staff }) {
  const staffAccept = staffPage.getByRole('button', { name: 'Accept', exact: true });
  const callResponse = page.waitForResponse(response =>
    response.request().method() === 'POST' && response.url().endsWith(`/consultations/${anonymous.consultation_id}/call/`));
  await page.locator('.inline-call-btn').filter({ visible: true }).first().click();
  const response = await callResponse;
  assert.equal(response.status(), 200);
  const { appointment_id: id } = await response.json();
  const appointment = `/api/appointments/${id}/`;
  await staffAccept.click();

  await page.waitForURL(url => url.pathname.endsWith('/video'), { timeout: 10000 });
  await page.locator('app-pre-join-lobby .camera-off-state').waitFor({ timeout: 15000 });
  await Promise.all([page, staffPage].map(client =>
    client.locator('app-pre-join-lobby').getByRole('button', { name: 'Join Audio-Only' }).click()));
  await verifyMedia([page, staffPage], 'Audio-only join', { withVideo: false });
  await Promise.all([
    page.locator('.controls-bar').getByRole('button', { name: 'Camera', exact: true }).click(),
    staffPage.locator('.controls-bar').getByRole('button', { name: 'Camera', exact: true }).click(),
  ]);
  await page.getByRole('button', { name: 'Turn Camera On' }).click();
  await verifyMedia([page, staffPage], 'Initial call');

  await api(appointment + 'add_participants/', 200, { token: staff.access, body: { participants_ids: [guestId] } });
  const guestUrl = new URL(`/counsellor/app/appointments?appointmentId=${id}&join=true`, guestPage.url()).href;
  const joinGuest = async () => {
    await guestPage.goto(guestUrl);
    await guestPage.locator('app-pre-join-lobby').getByRole('button', { name: 'Join Now' }).click();
  };
  await joinGuest();
  await verifyMedia([page, staffPage, guestPage], 'Invited counsellor joined');

  const moderatorResult = await api(appointment + 'mute_participant/', 200, {
    token: staff.access, body: { target_user_id: anonymous.user_id, muted: true },
  });
  assert(moderatorResult.tracks > 0, 'Backend muted at least one published microphone track');
  const mic = page.locator('.controls-bar').getByRole('button', { name: 'Microphone', exact: true });
  await page.locator('.video-grid .local-tile .muted-icon').waitFor({ timeout: 10000 });
  await mic.click();
  await verifyMedia([page, staffPage, guestPage], 'Student re-enabled microphone after moderation');

  await guestPage.locator('.controls-bar .leave-button').click();
  await guestPage.getByRole('button', { name: 'Leave call', exact: true }).click();
  await page.waitForFunction(() => document.querySelectorAll('.video-grid video[id^="video-"]').length === 1);
  await verifyMedia([page, staffPage], 'Remaining clients after guest left');
  await joinGuest();
  await verifyMedia([page, staffPage, guestPage], 'Guest rejoined the same call');
}

export async function checkCallClosed(pages) {
  await Promise.all(pages.map(page => page.waitForFunction(() =>
    !globalThis.smokePeers.some(peer => peer.connectionState === 'connected'), null, { timeout: 10000 })));
  console.log('Closing the consultation disconnected all three clients');
}
