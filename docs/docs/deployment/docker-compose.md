# Deployment with Docker Compose

This method deploys Sukoon @ NITSRI in Docker containers. It is the recommended approach for development, testing, and cloud environments.

## Prerequisites

- Docker Engine with a Compose plugin that supports up --wait
- Minimum 2 GB RAM
- A domain name (production) or `localhost` (development)

## Service Architecture

```mermaid
graph TD
    subgraph External Services
        LK[LiveKit - WebRTC SFU]
        SMTP[SMTP Server]
        SMS[SMS Gateway - optional]
    end

    subgraph Reverse Proxy
        NGINX[Nginx / Traefik / Caddy]
    end

    subgraph Frontends
        PRACT[Practitioner :8080]
        PAT[Patient :8081]
        ADM[Admin :8082]
    end

    subgraph Backend
        API[API :8000 - Django]
        CEL[Celery Worker]
        SCHED[Celery Beat]
        MIG[Migrate]
    end

    subgraph Data
        PG[(PostgreSQL :5432)]
        RD[(Redis :6379)]
    end

    NGINX --> PRACT
    NGINX --> PAT
    NGINX --> ADM
    PRACT --> API
    PAT --> API
    ADM --> API
    API --> PG
    API --> RD
    API --> LK
    CEL --> PG
    CEL --> RD
    CEL --> SMTP
    CEL --> SMS
    SCHED --> RD
    MIG --> PG
```

## Quick Start

### 1. Configure the environment

Clone the Sukoon repository and copy deploy/.env.example to .env. Set the tenant hostname, Django and LiveKit secrets, database credentials, and the production superuser before the first launch. Keep LIVEKIT_URL reachable by browsers and LIVEKIT_INTERNAL_URL reachable by Django. The bundled LiveKit service uses http://livekit:7880 internally. Set the public URL to the TLS hostname served by deploy/nginx/host-sukoon.conf.

### 2. Deploy and verify

Run the interactive helper from the repository root. The same helper accepts --skip-pull, --bootstrap and --yes to deploy an already checked-out revision to a new database unattended.

~~~bash
bash deploy/scripts/deploy.sh --skip-pull --scope all --bootstrap --yes
~~~

For an existing database, omit --bootstrap to retain its current provisioning. The helper waits for PostgreSQL and Redis, runs migrations, verifies the authenticated LiveKit room API during sync, and waits for healthy services and tenant routes. It exits with an error when those checks fail.

The equivalent commands for a fresh database are:

~~~bash
docker compose build api admin patient practitioner
docker compose up -d --wait db redis livekit
docker compose run --rm --no-deps -T migrate
docker compose run --rm --no-deps -T provision
docker compose run --rm --no-deps -T sync
docker compose up -d --wait api admin celery scheduler patient practitioner gateway
~~~

The setup jobs are in the optional setup profile. Explicitly targeting each job with docker compose run executes it without enabling the profile for normal app starts.

For a generic HCW deployment, you can provision each tenant manually as described below.

HCW@Home uses multi-tenancy with PostgreSQL schema isolation. Each tenant has its own data, users, and configuration. Tenants are created via the Django shell.

```bash
docker compose exec api python3 manage.py create_tenant
```


* **schema name**: localhost
* **name**: localhost
* **domain**: 127.0.0.1

```bash
docker compose exec api python3 manage.py tenant_command createsuperuser -s localhost
```

!!! tip "Multiple tenants"
    Repeat this process for each organization. Each tenant is fully isolated: separate users, consultations, configuration, and branding.

### 5. Load test data (optional)

```bash
docker compose exec api python manage.py tenant_command loaddata --schema=sukoon initial/TestData.json
```

This creates test users (password: `Test1234`). See the [README](https://github.com/HCW-home/hcw) for the full list.

## Services and Ports

| Service | Exposed Port | Description |
|---------|-------------|-------------|
| **practitioner** | 8080 | Practitioner interface (Angular) |
| **patient** | 8081 | Patient interface (Ionic) |
| **admin** | 8082 | Django admin interface |
| **api** | internal | REST API + WebSocket (Daphne) |
| **celery** | - | Asynchronous task worker |
| **scheduler** | - | Task scheduler (Celery Beat) |
| **db** | internal | PostgreSQL 15 |
| **redis** | internal | Redis 7 |

## Health Checks

Every long running service declares a health check, so `docker compose ps` reports the real state and the frontends only start once the API answers.

| Service | Probe |
|---------|-------|
| **api** | `GET /api/health/`, which runs before tenant resolution and checks PostgreSQL and Redis. Reported unhealthy while `MAINTENANCE=True` |
| **celery** | `celery inspect ping` against this worker only, so a healthy replica cannot mask a dead one |
| **scheduler** | Celery Beat has no remote control API: the beat process is checked with `pgrep` |
| **practitioner**, **patient**, **admin** | Local Nginx request, no backend call, so they stay green when the API is down |
| **db** | `pg_isready` |
| **redis** | `redis-cli ping` |

## Persistent Volumes

Data is stored in the `./data/` directory:

| Path | Content |
|------|---------|
| `./data/postgres_data/` | PostgreSQL data |
| `./data/redis_data/` | Redis data |
| `./data/uploads/` | Uploads (`MEDIA_ROOT`), shared by `api` and `celery`. Unused when S3 is configured |

!!! warning "Uploads permissions"
    The backend containers run as uid 1000. Create the directory with the right owner before the first start, otherwise every upload fails:
    ```bash
    mkdir -p data/uploads && sudo chown 1000:1000 data/uploads
    ```

