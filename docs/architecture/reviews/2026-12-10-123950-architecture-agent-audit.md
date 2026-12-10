# Architecture Review Report — Tailspin Toystore

**Date:** 2026-12-10
**Agent:** se-system-architecture-reviewer
**Scope:** server/, client/src/middleware.ts, k8s/, infra/, Dockerfiles, .github/workflows/

---

## 1. System Context Analysis

| Dimension | Assessment |
|-----------|-----------|
| **System type** | Traditional web app (Flask API + Astro/Svelte SPA) on AKS |
| **Complexity** | Growing — small-scale deployment (replicas: 1), but targeting AKS production |
| **Primary concerns** | Reliability (stateful SQLite on K8s), Security (debug endpoints, Flask debug mode), Operational Excellence (CI/CD consistency, image registry mismatch) |

### Selected Well-Architected Pillars

1. **Reliability** — SQLite statefulness, single-replica deployments, no PDB, ephemeral data
2. **Security** — Debug endpoints in production, Flask debug mode, API server access
3. **Operational Excellence** — Registry mismatch (ACR vs GHCR), proxy consistency, deployment safety

---

## 2. Findings

### F-01: SQLite on AKS — Ephemeral Data Loss on Every Pod Restart

| Field | Value |
|-------|-------|
| **Severity** | Critical |
| **Affected Components** | `server/Dockerfile`, `server/utils/database.py`, `k8s/server-deployment.yaml` |
| **Pillar** | Reliability |

**Description:** The server Dockerfile bakes `data/tailspin-toys.db` into the image at build time (`COPY data/tailspin-toys.db /app/data/tailspin-toys.db`). The Flask application writes to this file at runtime. Because no PersistentVolumeClaim is attached to the server pod, all data written after container start is **permanently lost** on every pod restart, deployment rollout, node eviction, or OOM kill. With `imagePullPolicy: Always`, every redeployment resets the database to the build-time snapshot.

**Impact:** Complete runtime data loss (carts, payments, reviews) on any pod lifecycle event. Incompatible with replicas > 1 (concurrent SQLite writes corrupt the file).

**Recommendation:**
- **Short term:** Attach a PersistentVolumeClaim (Azure Disk) with `ReadWriteOnce` to `/app/data` and use an init container to seed from the image if the PVC is empty.
- **Long term:** Migrate to PostgreSQL or Azure SQL (see Proposed ADR-001). This unblocks horizontal scaling (replicas > 1) and proper backup/restore.

---

### F-02: Debug Endpoints Enabled in Production Kubernetes Manifest

| Field | Value |
|-------|-------|
| **Severity** | High |
| **Affected Components** | `k8s/server-deployment.yaml`, `server/routes/debug.py` |
| **Pillar** | Security |

**Description:** The server deployment manifest sets `ENABLE_DEBUG_ENDPOINTS: "true"`. This activates `/api/debug/leak` which allows arbitrary memory allocation (a denial-of-service vector) and `/api/debug/leak/clear` which forces garbage collection. These endpoints require no authentication.

**Impact:** Any user who can reach the server service can intentionally OOM-kill the pod or degrade performance. The route is accessible through the client's middleware proxy since it forwards all `/api/*` paths.

**Recommendation:** Set `ENABLE_DEBUG_ENDPOINTS` to `"false"` in `k8s/server-deployment.yaml`. Use a separate debug-only overlay or Kustomize variant for staging/testing clusters only.

---

### F-03: Flask Development Server with debug=True in Container

| Field | Value |
|-------|-------|
| **Severity** | High |
| **Affected Components** | `server/app.py`, `server/Dockerfile` |
| **Pillar** | Security / Reliability |

**Description:** The Dockerfile CMD is `python app.py`, which triggers `app.run(debug=True)`. The Flask development server is single-threaded, not designed for production traffic, and `debug=True` enables the interactive Werkzeug debugger which can execute arbitrary Python code if reachable.

**Impact:** Single-threaded request handling causes request queuing under load. The Werkzeug debugger PIN can potentially be computed, enabling remote code execution.

**Recommendation:** Use a production WSGI server: `CMD ["gunicorn", "-w", "4", "-b", "0.0.0.0:5100", "app:app"]`. Add `gunicorn` to `server/requirements.txt`. Conditionally set `debug=True` only when `FLASK_ENV=development`.

---

### F-04: Container Image Registry Mismatch — ACR Provisioned but GHCR Used

| Field | Value |
|-------|-------|
| **Severity** | High |
| **Affected Components** | `infra/main.tf` (ACR module), `.github/workflows/server-deploy-aks.yml`, `.github/workflows/client-deploy-aks.yml`, `k8s/*.yaml` |
| **Pillar** | Operational Excellence |

**Description:** Terraform provisions a Premium ACR with `public_network_access_enabled = false` and an AcrPull RBAC binding for the AKS kubelet identity. However, the actual CI/CD workflows (`server-deploy-aks.yml`, `client-deploy-aks.yml`) push images to `ghcr.io` (GitHub Container Registry) and the K8s manifests reference GHCR paths. The ACR is provisioned, paid for, and unused.

**Impact:**
- Wasted Premium ACR cost (~$170/month minimum).
- The private-network security posture intended by ACR is bypassed — images are pulled from public GHCR instead.
- The RBAC module's AcrPull binding is non-functional.

**Recommendation:** Either (a) migrate image push/pull to ACR and configure the AKS-to-ACR private path, or (b) remove the ACR Terraform module and RBAC binding to eliminate cost and configuration drift. Document the decision in an ADR.

---

### F-05: No PodDisruptionBudget or Horizontal Pod Autoscaler

| Field | Value |
|-------|-------|
| **Severity** | Medium |
| **Affected Components** | `k8s/server-deployment.yaml`, `k8s/client-deployment.yaml` |
| **Pillar** | Reliability |

**Description:** Both deployments run `replicas: 1` with no PodDisruptionBudget (PDB) and no HorizontalPodAutoscaler (HPA). During node upgrades or spot evictions, the single pod is terminated with no guarantee of replacement readiness, causing downtime.

**Impact:** Any node maintenance or AKS upgrade causes full service outage (both server and client).

**Recommendation:**
- Increase server and client replicas to at least 2.
- Add PDBs: `minAvailable: 1` for each deployment.
- Add HPAs based on CPU/memory thresholds.
- Note: Server replicas > 1 is blocked by F-01 (SQLite). Resolve database migration first.

---

### F-06: Middleware Proxy Has No Timeout or Circuit Breaker

| Field | Value |
|-------|-------|
| **Severity** | Medium |
| **Affected Components** | `client/src/middleware.ts` |
| **Pillar** | Reliability |

**Description:** The Astro middleware forwards all `/api/*` requests to the Flask backend using `fetch()` with no timeout, retry logic, or circuit-breaker pattern. If the backend becomes unresponsive, client-side requests hang indefinitely until the Node.js runtime terminates them.

**Impact:** A slow or unresponsive backend causes cascading failures: the client's request pool is exhausted, and all users experience timeouts or hangs.

**Recommendation:** Add an `AbortController` with a configurable timeout (e.g., 10s) to the fetch call. Consider a lightweight circuit breaker (e.g., track consecutive failures and return 503 fast-fail).

---

### F-07: Middleware Forwards All Headers Including Host

| Field | Value |
|-------|-------|
| **Severity** | Medium |
| **Affected Components** | `client/src/middleware.ts` |
| **Pillar** | Security |

**Description:** The middleware passes `context.request.headers` directly to the backend, including the `Host` header (which contains the client's domain). This can confuse Flask's URL generation and potentially enable host-header injection if Flask trusts the forwarded host for redirect URLs.

**Impact:** Potential host-header poisoning; incorrect `url_for()` results in Flask responses.

**Recommendation:** Strip or rewrite the `Host` header before forwarding. Set `X-Forwarded-Host` and `X-Forwarded-Proto` explicitly. Consider using Flask's `ProxyFix` middleware.

---

### F-08: Client Dockerfile Installs Dev Dependencies in Production Image

| Field | Value |
|-------|-------|
| **Severity** | Medium |
| **Affected Components** | `client/Dockerfile` |
| **Pillar** | Operational Excellence / Security |

**Description:** The client Dockerfile runs `npm install` (not `npm ci --omit=dev`) and uses a single-stage build with `COPY . .`. This includes devDependencies in the production image. The `npm install` command also does not use a lockfile deterministically.

**Impact:** Larger image size (slower pulls, higher storage cost), broader attack surface from unnecessary packages, non-reproducible builds.

**Recommendation:** Use multi-stage build: build stage with full deps, runtime stage copies only `dist/` and production `node_modules`. Use `npm ci --omit=dev` in the runtime stage.

---

### F-09: No Dedicated Health Check Endpoint on Server

| Field | Value |
|-------|-------|
| **Severity** | Medium |
| **Affected Components** | `k8s/server-deployment.yaml`, `server/routes/` |
| **Pillar** | Reliability |

**Description:** Both liveness and readiness probes hit `/api/games`, which queries the SQLite database and returns a list of games. This is a heavyweight operation for a health check — it can fail due to database issues even when the HTTP server is healthy, and it adds unnecessary load.

**Impact:** Slow or failing database queries cause both liveness AND readiness probes to fail simultaneously, triggering a restart loop instead of allowing the pod to drain gracefully.

**Recommendation:** Create a lightweight `/api/health` endpoint returning `{"status": "ok"}` for liveness. Use `/api/health/ready` (which checks DB connectivity) for readiness. This separates "process alive" from "ready to serve traffic."

---

### F-10: AKS API Server Authorized IP Ranges Default to Empty

| Field | Value |
|-------|-------|
| **Severity** | Medium |
| **Affected Components** | `infra/variables.tf`, `infra/modules/aks/main.tf` |
| **Pillar** | Security |

**Description:** `api_server_authorized_ip_ranges` defaults to `[]` (unrestricted). While well-documented in comments, the default allows any IP on the internet to reach the Kubernetes API server.

**Impact:** Potential unauthorized access to the K8s control plane if credentials are leaked. Violates CIS AKS Benchmark 6.6.1.

**Recommendation:** Set a non-empty default or add a Terraform validation that requires at least one CIDR range when `environment = "prod"`. Populate with CI/CD agent egress IPs and operator ranges.

---

### F-11: No TLS Termination — Client Service Exposed via Plain HTTP

| Field | Value |
|-------|-------|
| **Severity** | Medium |
| **Affected Components** | `k8s/client-deployment.yaml` |
| **Pillar** | Security |

**Description:** The client K8s Service is `type: LoadBalancer` exposing port 80 (HTTP) directly. There is no Ingress controller, no TLS certificate, and no HTTPS redirect.

**Impact:** All traffic between users and the application travels unencrypted, including any session tokens or form data.

**Recommendation:** Deploy an Ingress controller (e.g., NGINX Ingress or Azure Application Gateway Ingress Controller) with cert-manager for automated Let's Encrypt TLS. Change the client Service to `ClusterIP` and route through the Ingress.

---

### F-12: Server Dockerfile Missing .dockerignore at Repo Root

| Field | Value |
|-------|-------|
| **Severity** | Low |
| **Affected Components** | `server/Dockerfile` |
| **Pillar** | Operational Excellence |

**Description:** The server Dockerfile uses the repo root as build context (`context: .` in the workflow) but has no root-level `.dockerignore`. While the `COPY server/` and `COPY data/` directives are selective, the entire repo is sent as build context, increasing build time.

**Impact:** Slower Docker builds due to large context transfer (includes `.git/`, `client/node_modules/`, etc.).

**Recommendation:** Add a root `.dockerignore` excluding `.git/`, `client/`, `infra/`, `docs/`, `*.md`, `node_modules/`.

---

## 3. Architecture Tensions Summary

| Tension | Status | Key Findings |
|---------|--------|-------------|
| SQLite on AKS | 🔴 Critical | F-01: Ephemeral data, no PVC, blocks scaling |
| Proxy pattern | 🟡 Medium | F-06, F-07: No timeout, header forwarding issues |
| Stateful backend | 🔴 Critical | F-01: File-based DB in ephemeral container |
| Terraform/AKS coupling | 🟡 Medium | F-04: ACR provisioned but unused; F-10: open API server |
| CI/CD safety | 🟡 Medium | F-02, F-03: Debug in prod; workflows have good OIDC + permissions |

---

## 4. What's Working Well

- **Terraform structure:** Clean module separation (networking, aks, acr, monitoring, rbac) with `prevent_destroy` lifecycle blocks, input validation, and comprehensive tagging via `local.common_tags`.
- **CI/CD pipeline security:** All workflows have explicit `permissions:` blocks (least-privilege), OIDC authentication to Azure (no long-lived secrets), and `id-token: write` scoped correctly.
- **K8s manifests:** Resource requests/limits defined, liveness/readiness probes present, correct namespace usage, proper label selectors.
- **Network security:** NSG with deny-all-inbound default, ACR with public access disabled (intent), AKS network policy enabled.
- **Infrastructure safety:** Resource group `prevent_deletion_if_contains_resources`, Key Vault soft-delete preservation, ACR retention policies.

---

## 5. Proposed ADRs

### ADR-001: Migrate from SQLite to PostgreSQL for Production Deployment

**Status:** Proposed
**Date:** 2026-12-10
**Deciders:** DevOps Team, Backend Engineering

#### Context

The Tailspin Toystore backend uses SQLite as its database, stored as a file at `data/tailspin-toys.db`. The file is baked into the Docker image at build time and written to at runtime. This architecture has these constraints on AKS:

1. **Data loss:** No PersistentVolumeClaim is attached. All runtime data is lost on pod restart.
2. **No horizontal scaling:** SQLite does not support concurrent writes from multiple processes/pods.
3. **No backup/restore:** No mechanism exists to back up the runtime database.
4. **Tight coupling:** `server/utils/database.py` hardcodes the SQLite path; `server/Dockerfile` copies the seed database.

#### Decision Drivers

- Production reliability requires data durability across pod lifecycle events
- Future scaling requires replicas > 1 for the server deployment
- AKS node upgrades will restart pods, losing all data each time
- Compliance may require point-in-time recovery capabilities

#### Options Considered

| Option | Pros | Cons |
|--------|------|------|
| **A. Azure Database for PostgreSQL Flexible Server** | Managed backups, HA, scales independently, supports multiple writers | Additional cost (~$50/month for Burstable B1ms), requires connection string management |
| **B. SQLite with PersistentVolumeClaim** | Minimal code change, no additional service | Still single-writer (replicas=1), Azure Disk is zonal (no zone redundancy), slower failover |
| **C. Azure SQL Database** | Fully managed, Microsoft ecosystem alignment | Higher cost, SQL Server dialect differences from SQLite |

#### Decision

**Recommended: Option A — Azure Database for PostgreSQL Flexible Server**

#### Rationale

- SQLAlchemy already abstracts the database dialect; changing the connection string is the primary code change.
- PostgreSQL supports concurrent connections, enabling horizontal pod scaling.
- Azure manages backups, patching, and HA (zone-redundant option available).
- Terraform module for `azurerm_postgresql_flexible_server` integrates with existing IaC pattern.

#### Consequences

- Add a `database` Terraform module under `infra/modules/database/`.
- Update `server/utils/database.py` to read `DATABASE_URL` from environment variable.
- Add `psycopg2-binary` to `server/requirements.txt`.
- Create a Kubernetes Secret (or use Azure Key Vault CSI driver) for the connection string.
- Seed data via a migration script or init job instead of `COPY` in Dockerfile.
- Remove `COPY data/tailspin-toys.db` from `server/Dockerfile`.

#### Migration Path

1. **Phase 1:** Add PVC for SQLite (immediate data durability, no code change).
2. **Phase 2:** Provision PostgreSQL via Terraform, update connection string, run migrations.
3. **Phase 3:** Remove SQLite references, increase server replicas, add HPA.

---

### ADR-002: Resolve Container Registry Strategy — ACR vs GHCR

**Status:** Proposed
**Date:** 2026-12-10
**Deciders:** DevOps Team

#### Context

Terraform provisions a Premium Azure Container Registry (ACR) with private network access and an AcrPull RBAC binding for the AKS kubelet identity. However, the actual CI/CD workflows push images to GitHub Container Registry (GHCR), and all Kubernetes manifests reference GHCR image paths. The ACR incurs cost but serves no function.

#### Decision Drivers

- Premium ACR costs ~$170/month minimum
- Private ACR provides network-level image pull security (images never traverse public internet)
- GHCR is free for public repositories and simpler to configure with GitHub Actions

#### Options Considered

| Option | Pros | Cons |
|--------|------|------|
| **A. Use ACR exclusively** | Private network pull, integrated with AKS identity, vulnerability scanning | Higher cost, requires private endpoint configuration, more complex CI auth |
| **B. Use GHCR exclusively** | Free, simpler CI/CD, already working | Public pull (unless org-private), no Azure network integration |
| **C. GHCR for CI/CD caching, ACR for production pulls** | Best of both — fast CI builds, private production pulls | Dual-push complexity, two registries to manage |

#### Decision

**Recommended: Option B (GHCR exclusively) for the current scale; revisit when moving to production.**

#### Rationale

- Current deployment is effectively a workshop/demo platform.
- GHCR is already working and integrated.
- Removing the unused ACR module saves cost and reduces configuration drift.
- When production-grade security is required, re-introduce ACR with proper private endpoints (Option A).

#### Consequences

- Remove `module "acr"` and `module "rbac"` from `infra/main.tf` (or gate behind a feature flag variable).
- Remove related outputs from `infra/outputs.tf`.
- Document the re-introduction path for production in a runbook.

---

## 6. Prioritized Action Items

| Priority | Finding | Effort | Impact |
|----------|---------|--------|--------|
| 🔴 P0 | F-01: Add PVC for SQLite (Phase 1); plan PostgreSQL migration | Medium | Prevents data loss |
| 🔴 P0 | F-02: Disable debug endpoints in production manifest | Trivial | Removes DoS vector |
| 🔴 P0 | F-03: Replace Flask dev server with Gunicorn | Low | Removes RCE risk, improves throughput |
| 🟠 P1 | F-04: Resolve ACR vs GHCR strategy | Low | Eliminates cost waste |
| 🟠 P1 | F-11: Add Ingress with TLS | Medium | Encrypts user traffic |
| 🟡 P2 | F-05: Add PDB and increase replicas (after F-01 resolved) | Low | Improves availability |
| 🟡 P2 | F-06: Add timeout to middleware proxy | Low | Prevents cascading failures |
| 🟡 P2 | F-09: Add dedicated health endpoints | Low | Improves probe reliability |
| 🟡 P2 | F-07: Fix header forwarding in middleware | Low | Prevents host injection |
| 🟢 P3 | F-08: Multi-stage client Dockerfile | Low | Reduces image size |
| 🟢 P3 | F-10: Enforce non-empty API server IP ranges for prod | Low | Hardens control plane |
| 🟢 P3 | F-12: Add root .dockerignore | Trivial | Faster builds |

---
_Generated by the `agent: architecture` agent (model `claude-opus-4.6`) on commit `0c186337d3bcbc599116b7247ebedae162c2cb41` in [run 48546358830](https://github.com/sombaner/tailspin-toystore/actions/runs/48546358830). Owner: @sombaner._
