import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const { chromium } = createRequire(import.meta.url)('playwright-core');
const [mode, sdkPath] = process.argv.slice(2);
assert(['tcp', 'turn-tls'].includes(mode) && sdkPath,
  'Usage: node smoke-livekit-transport.mjs tcp|turn-tls /path/to/livekit-client.umd.js < join.json');
const input = [];
for await (const chunk of process.stdin) input.push(chunk);
const { url, tokens } = JSON.parse(Buffer.concat(input));
assert.equal(tokens?.length, 2, 'Provide two short-lived tokens for the same disposable room');

const browser = await chromium.launch({
  executablePath: process.env.CHROME_BIN,
  args: ['--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream'],
});

async function connect(token) {
  const page = await browser.newPage();
  const origin = new URL('/__sukoon_media_probe', url.replace(/^ws/, 'http')).href;
  await page.route(origin, route => route.fulfill({ contentType: 'text/html', body: '<!doctype html>' }));
  await page.goto(origin);
  await page.addScriptTag({ path: sdkPath });
  await page.evaluate(async ({ url, token, mode }) => {
    globalThis.probePeers = [];
    globalThis.RTCPeerConnection = new Proxy(globalThis.RTCPeerConnection, {
      construct(target, args, newTarget) {
        const peer = Reflect.construct(target, args, newTarget);
        globalThis.probePeers.push(peer);
        return peer;
      },
    });
    const room = new globalThis.LivekitClient.Room();
    globalThis.probeRoom = room;
    await room.connect(url, token, mode === 'turn-tls' ? { rtcConfig: { iceTransportPolicy: 'relay' } } : {});
    await room.localParticipant.setMicrophoneEnabled(true);
    await room.localParticipant.setCameraEnabled(true);
  }, { url, token, mode });
  return page;
}

async function waitForMedia(page) {
  const deadline = Date.now() + 25000;
  let actual;
  do {
    actual = await page.evaluate(async mode => {
      const flowing = new Set();
      const candidates = new Set();
      for (const peer of globalThis.probePeers) {
        if (peer.connectionState !== 'connected') continue;
        const stats = await peer.getStats();
        for (const item of stats.values()) {
          if (item.type !== 'inbound-rtp' && item.type !== 'outbound-rtp') continue;
          const selected = stats.get(stats.get(item.transportId)?.selectedCandidatePairId);
          const local = stats.get(selected?.localCandidateId);
          const remote = stats.get(selected?.remoteCandidateId);
          const expected = mode === 'tcp'
            ? remote?.protocol === 'tcp' && local?.candidateType !== 'relay'
            : local?.candidateType === 'relay' && local.relayProtocol === 'tls' && local.url?.startsWith('turns:');
          if (!expected) continue;
          const packets = item.packetsReceived ?? item.packetsSent ?? 0;
          const frames = item.framesDecoded ?? item.framesEncoded ?? 0;
          if (packets < 10 || (item.kind === 'video' && frames < 3)) continue;
          flowing.add(`${item.type}:${item.kind}`);
          candidates.add(mode === 'tcp' ? `tcp:${remote.port}` : local.url);
        }
      }
      return { flowing: [...flowing], candidates: [...candidates] };
    }, mode);
    if (actual.flowing.length === 4) return actual.candidates;
    await new Promise(resolve => setTimeout(resolve, 500));
  } while (Date.now() < deadline);
  assert.fail(`${mode} did not carry four media streams: ${JSON.stringify(actual)}`);
}

try {
  const pages = await Promise.all(tokens.map(connect));
  const selected = await Promise.all(pages.map(waitForMedia));
  console.log(`${mode}: both participants sent and received audio packets and video frames via ${selected.map(item => item.join(', ')).join(' / ')}`);
  await Promise.all(pages.map(page => page.evaluate(() => globalThis.probeRoom.disconnect())));
} finally {
  await browser.close();
}
