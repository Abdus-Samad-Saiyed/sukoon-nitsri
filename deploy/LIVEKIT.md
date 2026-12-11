# LiveKit on a public VM

The public gateway uses TCP 443 for HTTPS and LiveKit signalling. WebRTC uses UDP 7882 when available and can fall back to direct TCP 7881. With TURN/TLS enabled, clients that cannot reach either media port can relay through TCP 443. UDP TURN uses 3478 and the relay range is 30000–30100.

## Enable TURN/TLS on a Sukoon VM

The VM needs the running Compose deployment, a Certbot-managed Nginx site, a valid public certificate covering the LiveKit DNS name, and HAProxy 2.8 or later. Keep the existing DNS records and allow public TCP 443 and 7881 at both the cloud and host firewalls. Port 5349 is a loopback connection from HAProxy to LiveKit.

```sh
sudo apt-get install haproxy
sudo bash deploy/scripts/enable-livekit-turn.sh lk.example.org sukoon.example.org
```

The second argument is the Certbot certificate name. The script backs up the previous configuration and recreates LiveKit. Schedule the first cutover for a time with no active calls. HAProxy terminates TLS and directs STUN requests to LiveKit. Nginx receives the HTTPS path and the original client address through PROXY protocol on loopback. The Certbot deploy hook refreshes HAProxy's certificate after renewal.

Repeat the setup after changing the Compose bridge subnet or the certificate lineage. A routine deploy reuses the Compose override and host proxy settings. Reconfigure the HTTPS and TURN endpoints together when changing DNS names.

## Test actual transport

Use two short-lived LiveKit room-join tokens scoped to the same disposable room. Supply JSON containing `url` and `tokens` to the probe over stdin. Run it with Playwright Core and a LiveKit Client UMD bundle from the same SDK version as the app.

```sh
node deploy/scripts/smoke-livekit-transport.mjs tcp /path/to/livekit-client.umd.js < join.json
node deploy/scripts/smoke-livekit-transport.mjs turn-tls /path/to/livekit-client.umd.js < join.json
```

Block UDP for the test browser with a process-scoped firewall rule before both runs. Also block TCP 7881 for the relay run. The probe requires inbound and outbound audio packets and video frames on the selected transport for both participants. Remove the temporary firewall rules and credentials when the run completes.

For a mobile call smoke with the shipped Student and Counsellor apps, run `smoke-sukoon.mjs` against a disposable tenant with `SUKOON_SMOKE_MOBILE=1` and a guest counsellor. Set `SUKOON_SMOKE_MEDIA_PATH=turn-tls` to require the relay during each call stage.
