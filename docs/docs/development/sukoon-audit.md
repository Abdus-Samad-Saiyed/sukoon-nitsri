# Sukoon audit and repair handoff

Audit started 8 December 2026 on `nit-srinagar` at `0c4e827f`. This is a working record of findings, decisions, and verification. The existing student and counsellor development environment edits and the untracked credentials PDF are outside the change set. Tests use disposable local data.

## Scope and plan

| Area | Approach | Acceptance evidence |
| --- | --- | --- |
| Django, tenancy, and integrations | Inventory runtime entry points, run the full Django test suite with native PostgreSQL and Redis, and check migrations on an empty database. Triage failures into code, test harness, or environment before making changes. | Full suite results, clean migration and tenant bootstrap, results for authorization, FHIR, calendar, messaging, encryption, and workflow tests that are present in the suite. |
| Student and counsellor apps | Run both browser suites, lint both apps, and build production bundles. Review core routes, auth, scheduling, anonymous queue and media paths against their backend contracts. | Build and browser suite results, plus browser smoke coverage of the apps served from their production subpaths. |
| Portal, gateway, and workers | Trace role links, API and WebSocket routing, Compose dependencies, image build contexts, and local/production deployment commands. | Verify startup ordering, role paths, built assets, API access, and a worker on the broker. |
| Sukoon workflow | Use an isolated tenant to exercise role login policy, anonymous session scheduling, assigned counsellor access, media, and temporary data cleanup. | Check the UI and API with synthetic records. Record where a mocked service or missing hardware limits the result. |
| Containers | After native checks, render Compose, build the current source, start an isolated stack, and repeat the smoke checks through Nginx. | Compose status, image build outcomes, health and route checks, and workflow results or the exact runtime blocker. |

The repository also includes Capacitor native projects, Debian packaging, MkDocs, and optional external providers. Review their build and deployment entry points and record the difference between review, local execution, and live integration coverage.

## Initial findings

- The Compose migration command ran an unconditional success message after `manage.py migrate`, causing the service to return a successful shell status even when migration failed.
- The image build contexts lacked `.dockerignore` files. A local backend `.env`, node modules, build caches, and generated output could enter the build context through `COPY . .`.
- The test workflow skips the counsellor browser suite even though the workspace has a working Karma target. Both browser suites passed the native baseline (15 student and 8 counsellor specs).
- Anonymous entry redirects to the booking wizard, whose guard and discovery endpoints require login on a newly provisioned tenant. The old entry page also exposes actions that omit the mandatory counsellor and slot. Use the wizard for new sessions, keep a separate resume screen, and allow narrow discovery of bookable session types, counsellor names, and slots when enabled for the tenant.
- The request timezone tests used hard-coded dates that had already passed and asserted superseded Paris semantics. Replace them with clock-controlled checks for the current campus booking contract. The model also serialized the host's timezone database into migrations, producing changes between hosts; use stable callables for the choices and default.
- The student lint run failed on the obsolete anonymous form. The counsellor lint run reported 163 pre-existing findings across its templates and TypeScript. Prioritize runtime and high-impact accessibility failures found by the smoke paths, and record the remaining lint backlog separately.
- The native student build hit the workspace drive's space limit while writing assets. Build the final bundles into the audit folder on the system drive.
- Eleven native baseline errors came from the attachment encryption rewrite calling `os.chown` on Windows. Guard the ownership step on platforms that provide it and compare rewrite modes to what the underlying filesystem actually supports.

## What changed

### Anonymous booking

The public entry point is `/student/anonymous`. It offers to resume an existing temporary session in the current browser tab. New visitors continue to `/student/new-request?anonymous=1`, choose the reason, counsellor and time, then send a single booking request. The wizard shows the resulting consultation on student home. Alias and note are optional. Both Chat and Call are booked session types on Sukoon.

`backend/consultations/views.py` handles public discovery only for `anonymous=1` and an enabled `anonymous_booking_enabled` tenant setting. This restricts discovery to the active scheduled `Chat session` and `Call session` reasons. The counsellor response contains IDs and first and last names. Slot responses omit practitioner email. Normal directory access still follows `public_organisations`. `sync_sukoon` manages discovery from `SUKOON_ANONYMOUS_BOOKING` (default `true` for Sukoon). An explicit unknown schema now stops the sync before it mutates tenant data.

`backend/api/views.py` creates the temporary user and appointment after checking the selected time and counsellor. The API contract requires those fields. Existing lifecycle tests verify that closing the session removes the temporary user, appointment and consultation, and that temporary records cannot be exported as PDF. The browser smoke script verifies this workflow against running services.

### Time, packaging, and startup

- `RequestSerializer` interprets times with no offset in `Asia/Kolkata`. Times with explicit offsets keep their instant. Both paths reject past times and respect the booking lead time. The regression tests pin the clock and exercise a request under an active Paris timezone.
- User migration `0058_stable_timezone_definition` replaces frozen timezone data with references to callables. The runtime choice list follows the installed timezone database and the default follows `DEFAULT_TIME_ZONE`. Existing timezone values remain intact.
- Removed a duplicate definition of the same temporary consultation expiry helper. The remaining implementation is shared by the cleanup tasks.
- Attachment rewrites still use a flushed temporary file and atomic replacement. They close the original file before replacement so Windows releases its handle, preserve the existing mode, and apply ownership on platforms that provide `chown`.
- The Django test runner only drops stale test tenants when Django actually created a test database. Running storage and cryptography unit tests alone previously ran cleanup against the configured application database.
- Docker build contexts exclude local `.env` files, dependency directories, and generated files. Python and Node builders use slim Bookworm images. The backend declares PostgreSQL client libraries and runtime health check tools explicitly. Frontend installs use the Yarn lockfiles. The reverse proxy handles TLS outside the frontend images.
- Compose propagates a failed migration and passes the public backend URL to the runtime sync. `local-host.ps1` uses Compose health waits and stops on startup failure. The Debian backend install list now includes all Django apps required by the settings and URL configuration.
- CI runs both browser unit suites. Student lint passes. The counsellor lint backlog needs its own pass, particularly keyboard interaction in custom controls, then the lint step can be made mandatory.
- The generated tenant OpenAPI document initially failed validation because several auth responses embedded a response object where a schema belonged. The identity, token, anonymous booking and verification code annotations now emit valid response objects. Schema generation still reports warnings and incomplete APIView inference. Validate with `python manage.py tenant_command spectacular --schema sukoon --file openapi.yaml --validate`.

## Reproduce

### Native

Provide disposable PostgreSQL and Redis instances through `DATABASE_*` and `REDIS_*`, an isolated `MEDIA_ROOT`, and a local `DJANGOSECRET_KEY`. Set `PYTHON_DOTENV_DISABLED=1` to bypass an existing `backend/.env`. Use `DEBUG=True` for local settings. The Django test runner expects PostgreSQL schemas and cannot run on SQLite.

```bash
cd backend
python manage.py test --noinput --verbosity 2
python manage.py migrate --noinput
python manage.py bootstrap_tenant
python manage.py sync_sukoon --schema sukoon
python manage.py check
python manage.py makemigrations --check --dry-run
```

Run `npm run build` and `npm run test -- --watch=false --browsers=ChromeHeadless` separately from `patient/` and `practitioner/`. Set `CHROME_BIN` if Chrome cannot be found. Run `npm run lint` in `patient/` and `npm exec -- ng lint` in `practitioner/`. For browser smoke, serve the production bundles under their configured subpaths with `deploy/nginx/sukoon.conf`. Start Daphne, a Celery worker and LiveKit locally, configure the tenant's public URLs to point to the local gateway, and use the same LiveKit API key and secret on both sides.

### Docker

Start with the [Compose runbook](../deployment/docker-compose.md). The application containers share one backend image tag. Build `api` before running `migrate`, `provision`, or the Celery services so they use the current source. Always use another Compose project and isolated bind mounts for regression verification. The Windows local host helper seeds demo accounts that can also be used for smoke checks. For a local Docker LiveKit run, use a locally reachable node IP with `rtc.use_external_ip: false`; production routing has different requirements.

### Browser smoke against either stack

Use `deploy/scripts/smoke-sukoon.mjs` only with disposable data. It expects a verified active counsellor with bookable availability, a verified student, an admin, and a shared test password. It checks the default student password policy, so leave `enable_patient_password_login` disabled. Set `SUKOON_SMOKE_URL`, `SUKOON_SMOKE_PASSWORD`, and optionally `SUKOON_SMOKE_COUNSELLOR`, `SUKOON_SMOKE_COUNSELLOR_NAME`, `SUKOON_SMOKE_STUDENT` and `SUKOON_SMOKE_ADMIN`. For the local host helper's sample counsellor, set the display name to `Ananya Sharma`.

Install `playwright-core` in a scratch directory and point `NODE_PATH` at its `node_modules`. Set `CHROME_BIN` to the Chrome executable. Optionally set `SUKOON_SMOKE_LIVEKIT_JS` to `patient/node_modules/livekit-client/dist/livekit-client.umd.js` via an absolute path. This adds a two-browser LiveKit check using a synthetic microphone. Run `node deploy/scripts/smoke-sukoon.mjs` from the repository root.

For the application-level call test, set `SUKOON_SMOKE_GUEST_COUNSELLOR` to a second verified active counsellor on the disposable tenant using the same test password. This runs the shipped video screens in three isolated browser contexts and uses synthetic cameras and microphones. The student starts the call from their consultation, the assigned counsellor accepts the incoming alert, and the invited counsellor joins the same appointment. The test checks flowing RTP and video frames in both directions, mute and local re-enable, guest leave and rejoin, and disconnecting all three clients when the consultation closes. It prints the actual ICE protocol selected by each client.

## Verification results

### Without Docker

- Baseline Django run discovered 692 tests and reported two time validation failures, eleven encryption rewrite errors and ten skips. The first repair run found 694 tests. It started before the final storage changes and also exposed an unclosed download handle in the admin attachment test. The last focused run passed all 98 tests for booking, timezone handling, attachment access and encryption. The filesystem and object-store cryptography suites also passed all 79 tests with the database unreachable, confirming that those unit tests no longer query tenant tables.
- PostgreSQL 18 and Redis ran as isolated native processes. Clean migrations, tenant bootstrap, runtime sync, system checks and the migration drift check passed. The Celery worker answered a broker ping and completed tasks triggered by the smoke flow.
- Both production builds passed. Headless Chrome ran 15 student and 8 counsellor specs successfully. Student lint passed. Counsellor lint still reports its 163 baseline findings. Build warnings about existing CommonJS dependencies and unit test warnings about Ionicons remain.
- Native Nginx served the portal and both production subpaths. The smoke passed counsellor and admin sign-in, student password policy, anonymous booking, counsellor consultation and appointment access, PDF restriction, WebSocket upgrade, two-client LiveKit with a synthetic microphone, and temporary data removal.
- MkDocs built the English and French sites. OpenAPI validation passed in the tenant context, with remaining generator diagnostics for endpoints with incomplete schema annotations. The PowerShell local host script and both deployment shell scripts passed syntax checks. The Debian install recipe dry run included all required apps.

### With Docker

- Built the backend, admin, student and counsellor images from source with Docker Engine in an isolated WSL distribution. The frontend builds required host build networking for WSL DNS and separate dependency caches for concurrent Yarn installs. Runtime services used the normal Compose network. The gateway was on loopback port `8220` and LiveKit advertised a loopback address for the browser check.
- Compose rendered successfully. PostgreSQL 15, Redis, LiveKit, Daphne, Celery, the scheduler and both frontend services passed their configured health checks. The gateway returned HTTP 200 for all role entry points, API health and an admin CSS asset. A migration pointed at an unreachable database returned failure. The real migration, provisioning, seed, runtime sync and drift check succeeded.
- The browser smoke passed on the Compose gateway, including actual LiveKit room connections and receipt of a synthetic microphone track. The latest backend image passed the same 98 focused tests as the native run.
- The full container Django run subsequently completed with 694 tests and 10 skips. No failures or errors were reported. The later LiveKit endpoint change has a separate media server test run.

### Follow-up LiveKit call verification

- The shipped student and counsellor apps exchanged live audio packets and decoded video frames in all directions. The third browser joined, left, and rejoined while the two remaining browsers continued to exchange media. Closing the session removed all three connections.
- Native LiveKit selected UDP. In Docker under WSL, the call selected ICE over TCP. Both were tested on the same Windows host using distinct browser contexts and accounts.
- The Docker call initially returned HTTP 500 when the counsellor tried to mute the student. Django was reaching itself through the browser's loopback URL. The optional `LIVEKIT_INTERNAL_URL` lets Django reach the Compose service while the browser keeps its existing public URL. The post-fix call passed server-side mute and the student could re-enable audio locally.
- Repeated the call on both stacks. The audio-only lobby joined without sending video, received audio played in both browsers, and the camera opt-in enabled video. All 14 media server tests also passed in both environments.

## Coverage boundaries

- Both Angular web apps are in scope. Native Android/iOS packages and physical cameras or microphones were not exercised. Synthetic track verification covers a local media connection. TURN on an external network still needs a separate device and network check.
- Live SMTP, SMS, SSO, push, S3, external transcription and production infrastructure need their own configured test accounts. The local suite exercises repository code with test doubles where available. Debian install contents were reviewed; building and installing a `.deb` on a clean Debian host is separate.
- The anonymous booking smoke uses scheduled appointments. Queue-based workflows are covered only where exercised by the backend suite. The handoff distinguishes the smoke result from general production coverage.

## Follow-up priorities

1. Finish the counsellor accessibility backlog in keyboard-operated controls before making its current lint checks required in CI.
2. Fill in missing OpenAPI response serializers and tenant JWT authentication metadata. The validated document still has incomplete coverage for some operations.
3. Add an environment with test credentials for passwordless delivery and external integrations. Run native mobile and campus network media checks there.
- The local host has PostgreSQL, Redis, Chrome and an existing Python 3.14 virtual environment. A Docker CLI and a WSL distribution were absent on the initial inventory. Container runtime verification is a separate step after native verification.


### Windows launcher preflight

Run local-host.ps1 -Mode Native or local-host.ps1 -Mode Docker from PowerShell. Auto selects Docker when the active daemon responds and otherwise uses Native. Add -NonInteractive for scripts and CI. A missing required dependency exits with a remediation message in that mode. Interactive installs and service starts require a yes at the prompt.

Native mode uses the project virtualenv and the PostgreSQL and Redis connection settings from backend/.env or the process environment. The two local frontend directories use their checked-in Yarn lockfiles. -NoBuild requires existing bundles or locally built Docker images. Supply the official Windows LiveKit binary via -LiveKitExecutable or place it in data/local. For external LiveKit, supply the public URL, matching key and secret, and a private API URL if Django uses a different address. -LiveKitPort in Native mode changes signalling and the next two ports carry WebRTC TCP and UDP.

Local HTTP works for the portal and app routes over LAN. Browser camera and microphone access on another device requires HTTPS and a trusted certificate. The smoke scripts use localhost and synthetic cameras and microphones.
