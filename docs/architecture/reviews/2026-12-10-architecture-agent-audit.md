# System Architecture Review — Tailspin Toys

**Date:** 2026-12-10  
**Reviewer:** se-system-architecture-reviewer (automated)  
**Scope:** server/, client/src/middleware.ts, k8s/, infra/, Dockerfiles, .github/workflows/  

---

## Context Analysis

**System type:** Traditional web application (Flask API + Astro/Svelte SPA) deployed on AKS  
**Scale:** Workshop/demo platform; infrastructure is production-grade (AKS Standard tier, Premium ACR, autoscaling node pools)  
**Primary concerns:** Reliability (stateful backend on K8s), Operational Excellence (CI/CD safety, observability), Security (debug exposure, network controls)

**Selected Well-Architected Pillars:** Reliability, Operational Excellence, Security  

---

## Findings

### CRITICAL

#### C-1: SQLite as Production Database on AKS — Data Loss on Every Pod Restart

| Attribute | Detail |
|-----------|--------|
| **Severity** | Critical |
| **Component** | `server/utils/database.py`, `server/Dockerfile`, `k8s/server-deployment.yaml` |
| **Impact** | The SQLite database file (`data/tailspin-toys.db`) is baked into the Docker image at build time (`COPY data/tailspin-toys.db /app/data/`). There is no PersistentVolumeClaim. Every pod restart, reschedule, or deploy resets data to the image snapshot. Scaling replicas > 1 creates independent, diverging databases. Write contention will cause `SQLITE_BUSY` errors under concurrent requests. This violates reliability for any workload beyond a read-only demo. |
| **Recommendation** | **Short-term:** Attach a PersistentVolumeClaim with `ReadWriteOnce` and keep replicas at 1. **Long-term:** Migrate to Azure Database for PostgreSQL Flexible Server or Azure SQL. See Proposed ADR-001 below. |

---

### HIGH

#### H-1: Debug Endpoints Enabled in Production Kubernetes Deployment

| Attribute | Detail |
|-----------|--------|
| **Severity** | High |
| **Component** | `k8s/server-deployment.yaml` line 29 |
| **Impact** | `ENABLE_DEBUG_ENDPOINTS: "true"` is hardcoded in the server deployment manifest. The `debug_bp` blueprint is registered, exposing diagnostic endpoints to the cluster (and transitively to the internet via the client proxy). This can leak internal state, database contents, or configuration. |
| **Recommendation** | Remove the env var or set it to `"false"` in the K8s manifest. Debug endpoints should only be enabled via a separate debug overlay or port-forward in non-production environments. |

#### H-2: Flask Development Server Used in Production

| Attribute | Detail |
|-----------|--------|
| **Severity** | High |
| **Component** | `server/Dockerfile` line 25, `server/app.py` line 29 |
| **Impact** | The Dockerfile runs `python app.py`, which invokes `app.run(debug=True)` — Flask's single-threaded, non-production development server. It is not designed for concurrent traffic, has no worker management, and `debug=True` enables the interactive debugger (potential RCE via Werkzeug debugger PIN). |
| **Recommendation** | Use a production WSGI server: `CMD ["gunicorn", "-w", "4", "-b", "0.0.0.0:5100", "app:app"]`. Add `gunicorn` to `server/requirements.txt`. Remove `debug=True` or gate it with an environment variable that defaults to `False`. See Proposed ADR-002. |

#### H-3: Single Replica Deployments with No Disruption Budgets or Autoscaling

| Attribute | Detail |
|-----------|--------|
| **Severity** | High |
| **Component** | `k8s/server-deployment.yaml`, `k8s/client-deployment.yaml` |
| **Impact** | Both deployments run `replicas: 1`. No `PodDisruptionBudget` or `HorizontalPodAutoscaler` resources exist. A single node drain, OOM kill, or failed health check causes complete downtime. The AKS cluster has min 2 nodes with autoscaling, but the application layer offers zero redundancy. |
| **Recommendation** | Set `replicas: 2` minimum for client. For server, this is blocked by C-1 (SQLite) until the database is externalized. Add `PodDisruptionBudget` (minAvailable: 1) for both. Add HPA targeting CPU/memory for the client. |

#### H-4: No Kubernetes NetworkPolicy — All Pods Can Communicate Freely

| Attribute | Detail |
|-----------|--------|
| **Severity** | High |
| **Component** | `k8s/` directory, `infra/modules/aks/main.tf` |
| **Impact** | AKS is configured with `network_policy = "azure"` (good), but no `NetworkPolicy` resources are defined in `k8s/`. Any compromised pod can reach any other pod or service in the cluster, including the server's database traffic. |
| **Recommendation** | Add a default-deny ingress NetworkPolicy for the `tail-spin` namespace and explicit allow rules: client → server:5100, and deny all else. |

#### H-5: No Structured Logging or Correlation IDs in Backend

| Attribute | Detail |
|-----------|--------|
| **Severity** | High |
| **Component** | `server/routes/*.py`, `server/app.py` |
| **Impact** | No logging framework is configured. Route handlers use no `logging` calls. There are no correlation IDs, no request/response logging, no structured JSON output. Application Insights is provisioned in Terraform but never integrated into the Flask app. The monitoring infrastructure is effectively unused. This violates Constitution Principle V (Observability). |
| **Recommendation** | Configure Python `logging` with JSON formatter (e.g., `python-json-logger`). Add Flask middleware to generate and propagate correlation IDs via `X-Correlation-ID` header. Integrate `opencensus-ext-azure` or `opentelemetry-sdk` to export traces to Application Insights. |

---

### MEDIUM

#### M-1: Middleware Proxy Has No Timeout, Retry, or Circuit Breaker

| Attribute | Detail |
|-----------|--------|
| **Severity** | Medium |
| **Component** | `client/src/middleware.ts` |
| **Impact** | The Astro middleware proxies all `/api/*` requests to the Flask backend via a bare `fetch()` with no timeout. If the backend hangs, the client connection hangs indefinitely, consuming resources. There is no retry logic for transient failures and no circuit breaker to shed load during backend outages. The `console.error` on line 37 is the only error handling. |
| **Recommendation** | Add `AbortController` with a timeout (e.g., 30s). Consider retry with exponential backoff for idempotent GET requests. Return structured error responses with appropriate status codes (502, 504). |

#### M-2: Client Dockerfile Not Multi-Stage — Includes Build Toolchain in Production Image

| Attribute | Detail |
|-----------|--------|
| **Severity** | Medium |
| **Component** | `client/Dockerfile` |
| **Impact** | The Dockerfile uses a single `FROM node:lts` stage. The final image includes npm, the full Node.js development toolchain, and all source files. This increases image size, attack surface, and cold-start time. |
| **Recommendation** | Use a multi-stage build: build in `node:lts`, copy only `dist/` and production `node_modules` to a slim runtime stage (e.g., `node:lts-slim` or `node:lts-alpine`). |

#### M-3: Server Dockerfile Missing .dockerignore

| Attribute | Detail |
|-----------|--------|
| **Severity** | Medium |
| **Component** | `server/Dockerfile` (root context) |
| **Impact** | Only `client/.dockerignore` exists. The server Dockerfile uses `COPY server/ /app/server/` which may include `__pycache__`, `.pyc` files, test files, and other non-production artifacts. While the COPY path is scoped, there is no `.dockerignore` at the repo root to protect the broader build context. |
| **Recommendation** | Add a root-level `.dockerignore` excluding `__pycache__`, `*.pyc`, `server/tests/`, `.git/`, `node_modules/`, `infra/`, `docs/`. |

#### M-4: No `timeout-minutes` on Workflow Jobs

| Attribute | Detail |
|-----------|--------|
| **Severity** | Medium |
| **Component** | `.github/workflows/app-deploy.yml`, `docker-build.yml`, `infra-deploy.yml`, `server-deploy-aks.yml`, `client-deploy-aks.yml`, `run-tests.yml` |
| **Impact** | None of the reviewed workflows define `timeout-minutes` on their jobs. A hung Terraform apply, stuck Docker build, or unresponsive AKS API will consume runner minutes indefinitely. The constitution requires `timeout-minutes` on all jobs. |
| **Recommendation** | Add `timeout-minutes: 30` (or appropriate per job type) to every job definition. |

#### M-5: No Deployment Rollback or Failure Notification Steps

| Attribute | Detail |
|-----------|--------|
| **Severity** | Medium |
| **Component** | `.github/workflows/app-deploy.yml`, `server-deploy-aks.yml`, `client-deploy-aks.yml` |
| **Impact** | Deploy workflows apply manifests and wait for rollout, but have no `if: failure()` steps for rollback (`kubectl rollout undo`) or notifications (Slack, Teams, GitHub issue). A failed deployment leaves a partially-rolled-out state with no alerting. The constitution requires rollback/failure notification steps. |
| **Recommendation** | Add `if: failure()` steps that run `kubectl rollout undo` and create a GitHub issue or send a notification. |

#### M-6: AKS API Server Authorized IP Ranges Default to Empty (Unrestricted)

| Attribute | Detail |
|-----------|--------|
| **Severity** | Medium |
| **Component** | `infra/variables.tf` line 121-125, `infra/modules/aks/main.tf` line 46-53 |
| **Impact** | `api_server_authorized_ip_ranges` defaults to `[]`, which means the Kubernetes API server is reachable from any IP on the internet. The code comments acknowledge this is "not recommended for production" and reference CIS AKS Benchmark 6.6.1, but the default is still empty. |
| **Recommendation** | Change the default to a sentinel value that forces explicit configuration, or add a Terraform validation that rejects an empty list when `environment == "prod"`. |

#### M-7: Container Images Tagged with `:latest` — No Immutable Versioning

| Attribute | Detail |
|-----------|--------|
| **Severity** | Medium |
| **Component** | `k8s/server-deployment.yaml` line 23, `k8s/client-deployment.yaml` line 23 |
| **Impact** | Both deployments reference `:latest` tags with `imagePullPolicy: Always`. While CI substitutes the tag, the base manifests in the repo use `:latest`, making it impossible to audit which version is running or roll back to a specific build. `imagePullPolicy: Always` mitigates stale cache but adds latency to every pod start. |
| **Recommendation** | Use immutable, semantic or SHA-based tags in manifests. CI should substitute the tag and the rendered manifest should be committed or stored as a deployment artifact. |

#### M-8: ACR Private Endpoint Not Provisioned — Image Pull Path Broken

| Attribute | Detail |
|-----------|--------|
| **Severity** | Medium |
| **Component** | `infra/modules/acr/main.tf`, `infra/main.tf` |
| **Impact** | ACR has `public_network_access_enabled = false`, but no private endpoint or VNet service endpoint is defined in Terraform. This means AKS kubelet cannot pull images from ACR over the network, causing `ImagePullBackOff` errors at deploy time. The ACR module comments acknowledge this gap. |
| **Recommendation** | Add an `azurerm_private_endpoint` resource for ACR on the AKS subnet, or temporarily set `public_network_access_enabled = true` until the private endpoint is configured. Note: the deploy workflows currently push to GHCR (not ACR), so the immediate impact depends on which registry AKS actually pulls from. |

---

### LOW

#### L-1: K8s Manifests Use `ghcr.io` but Terraform Provisions ACR

| Attribute | Detail |
|-----------|--------|
| **Severity** | Low |
| **Component** | `k8s/*.yaml`, `infra/modules/acr/`, `.github/workflows/server-deploy-aks.yml`, `client-deploy-aks.yml` |
| **Impact** | The K8s manifests and per-component deploy workflows reference `ghcr.io`, while Terraform provisions Azure Container Registry with RBAC for AKS. The `docker-build.yml` workflow pushes to ACR. This creates confusion about the canonical image registry and may leave ACR unused or create a split-brain where some deploys use GHCR and others use ACR. |
| **Recommendation** | Standardize on a single registry. If using GHCR, remove ACR from Terraform (cost savings). If using ACR, update K8s manifests and deploy workflows to reference ACR. |

#### L-2: Readiness Probe on Server Hits `/api/games` — Expensive for Health Check

| Attribute | Detail |
|-----------|--------|
| **Severity** | Low |
| **Component** | `k8s/server-deployment.yaml` lines 32-39 |
| **Impact** | The readiness and liveness probes hit `/api/games`, which queries the database. Under load, frequent health check queries add overhead. A failed database connection will also cause the pod to be marked unready, which is correct for readiness but may be too aggressive for liveness (causing unnecessary restarts). |
| **Recommendation** | Add a lightweight `/api/health` endpoint that returns 200 OK without database queries for the liveness probe. Keep the readiness probe on a path that validates database connectivity (e.g., `/api/health/ready`). |

---

## Pillar Summaries

### Reliability

The most significant reliability gap is the SQLite database architecture (C-1). It is fundamentally incompatible with Kubernetes' ephemeral pod model and prevents horizontal scaling. Combined with single-replica deployments (H-3) and no disruption budgets, the system has zero fault tolerance. The middleware proxy (M-1) can amplify backend failures by holding connections open indefinitely.

### Operational Excellence

Observability infrastructure (Application Insights, Log Analytics) is provisioned but completely disconnected from the application (H-5). No structured logs, no correlation IDs, no traces. CI/CD workflows lack timeout-minutes (M-4), rollback steps (M-5), and have inconsistent registry usage (L-1). The gap between infrastructure investment and application integration is the largest operational risk.

### Security

Debug endpoints are enabled in production (H-1), Flask runs with `debug=True` (H-2), and no NetworkPolicy restricts pod-to-pod traffic (H-4). The AKS API server is open to the internet by default (M-6). These are individually significant and collectively represent a broad attack surface. Detailed vulnerability analysis is deferred to the security reviewer.

---

## Proposed ADRs

### ADR-001: Migrate from SQLite to Managed PostgreSQL for Production Deployments

**Status:** Proposed  
**Date:** 2026-12-10  
**Context:** Tailspin Toys uses SQLite as its database, stored as a file baked into the server Docker image. This was appropriate for initial development and workshop demos but creates critical issues in a Kubernetes deployment:

1. **Data loss:** Every pod restart resets the database to the image snapshot. No persistent volume is configured.
2. **No horizontal scaling:** SQLite does not support concurrent writes from multiple processes/pods. Scaling replicas > 1 creates independent, diverging databases.
3. **No backup/recovery:** There is no backup mechanism for a file inside a container's ephemeral filesystem.
4. **Operational opacity:** SQLite has no connection pooling, query logging, or metrics integration.

**Decision Drivers:**
- The AKS infrastructure supports production workloads (Standard tier, autoscaling, monitoring)
- The application handles financial transactions (payments, cart) where data loss is unacceptable
- The constitution mandates structured logging and observability, which require a database that emits telemetry

**Options Considered:**

| Option | Pros | Cons |
|--------|------|------|
| **A. SQLite + PVC (ReadWriteOnce)** | Minimal code change; works for single replica | Still limits to 1 replica; PVC failover is slow; no connection pooling |
| **B. Azure Database for PostgreSQL Flexible Server** | Managed backups, HA, scaling, monitoring, connection pooling; Azure-native integration | Requires SQLAlchemy connection string change and schema migration; monthly cost (~$50-150/mo for Basic) |
| **C. Azure SQL Database** | Managed, serverless tier available, Azure-native | T-SQL dialect differences; heavier migration effort |

**Decision:** Option B — Azure Database for PostgreSQL Flexible Server

**Rationale:**
- SQLAlchemy supports PostgreSQL natively; migration requires changing the connection string and running `alembic` migrations
- PostgreSQL is the most common production database for Flask/SQLAlchemy applications
- Azure Flexible Server provides built-in HA, automated backups, and integration with Azure Monitor
- Cost is proportional to usage with the Burstable tier

**Consequences:**
- Add `psycopg2-binary` to `server/requirements.txt`
- Add Terraform module for `azurerm_postgresql_flexible_server` in `infra/modules/database/`
- Update `server/utils/database.py` to read `DATABASE_URL` from environment variable
- Add Kubernetes secret for database connection string
- Run schema migration with Alembic before first deployment
- Server replicas can be increased to 2+ after migration

---

### ADR-002: Replace Flask Development Server with Gunicorn for Production

**Status:** Proposed  
**Date:** 2026-12-10  
**Context:** The server Dockerfile runs `python app.py`, which starts Flask's built-in development server with `debug=True`. This server:

- Is single-threaded and cannot handle concurrent requests
- Enables the Werkzeug interactive debugger (security risk)
- Has no worker management, graceful shutdown, or request queuing
- Is explicitly documented by Flask as "not suitable for production"

**Decision:** Use Gunicorn as the WSGI server in the production Docker image.

**Implementation:**
1. Add `gunicorn` to `server/requirements.txt`
2. Change Dockerfile CMD to: `CMD ["gunicorn", "-w", "4", "-b", "0.0.0.0:5100", "--timeout", "120", "--access-logfile", "-", "--error-logfile", "-", "app:app"]`
3. Gate `debug=True` in `app.py` behind `FLASK_DEBUG` environment variable (default: `False`)
4. Update K8s liveness probe timeout to account for Gunicorn worker restart time

**Consequences:**
- 4x concurrency improvement with 4 workers
- Graceful shutdown on SIGTERM (Kubernetes pod termination)
- Access logs written to stdout (collected by Log Analytics OMS agent)
- Werkzeug debugger disabled in production

---

## Summary Table

| ID | Severity | Component | Finding |
|----|----------|-----------|---------|
| C-1 | Critical | Database / K8s / Docker | SQLite baked into image; data lost on every restart; no scaling |
| H-1 | High | K8s manifest | Debug endpoints enabled in production |
| H-2 | High | Dockerfile / app.py | Flask dev server with debug=True in production |
| H-3 | High | K8s manifests | Single replica, no PDB, no HPA |
| H-4 | High | K8s manifests | No NetworkPolicy despite policy engine enabled |
| H-5 | High | Server application | No logging, no correlation IDs, App Insights unused |
| M-1 | Medium | Middleware proxy | No timeout/retry/circuit-breaker |
| M-2 | Medium | Client Dockerfile | Single-stage build includes toolchain |
| M-3 | Medium | Server Dockerfile | No .dockerignore at repo root |
| M-4 | Medium | CI/CD workflows | No timeout-minutes on jobs |
| M-5 | Medium | CI/CD workflows | No rollback or failure notification |
| M-6 | Medium | Terraform / AKS | API server open to all IPs by default |
| M-7 | Medium | K8s manifests | :latest image tags, no immutable versioning |
| M-8 | Medium | Terraform / ACR | Private endpoint missing; image pull path broken |
| L-1 | Low | K8s / Terraform / CI | Split registry: GHCR in manifests, ACR in Terraform |
| L-2 | Low | K8s manifest | Health probes hit database query endpoint |

**Totals:** 1 Critical, 5 High, 8 Medium, 2 Low
