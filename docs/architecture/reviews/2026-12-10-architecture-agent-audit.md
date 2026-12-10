# System Architecture Review — Tailspin Toys

**Agent:** `se-system-architecture-reviewer`
**Date:** 2026-12-10
**Scope:** `server/`, `client/src/middleware.ts`, `k8s/`, `infra/`, Dockerfiles, `.github/workflows/`

---

## Context Analysis

| Dimension | Assessment |
|-----------|-----------|
| System type | Traditional Web App — Flask API + Astro/Svelte SPA, SQLite persistence, deployed to AKS |
| Scale | Workshop/demo platform; architecture is production-shaped (AKS, Terraform, OIDC CI/CD) but uses SQLite — single-writer, file-based |
| Primary concerns | **Reliability** (stateful backend on K8s), **Security** (debug endpoints, container hardening), **Operational Excellence** (CI/CD safety, observability gaps) |

### Selected Well-Architected Pillars
1. **Reliability** — SQLite statefulness, single-replica design, lack of PDB/NetworkPolicy
2. **Security** — Debug endpoints in production, container user context, API server access
3. **Operational Excellence** — Observability gaps, structured logging, deployment safety

---

## Findings

### CRITICAL

#### C-1 — Debug endpoints enabled in production K8s deployment

| Field | Detail |
|-------|--------|
| **Severity** | Critical |
| **Component** | `k8s/server-deployment.yaml` line 28–29 |
| **Impact** | The `ENABLE_DEBUG_ENDPOINTS` env var is set to `"true"` in the server deployment manifest. This exposes `/api/debug/leak` which allows arbitrary memory allocation (intentional OOM), and `/api/debug/leak/clear` which triggers garbage collection. Any actor with network access to the server pod can crash it or degrade performance for all users. |
| **Recommendation** | Remove `ENABLE_DEBUG_ENDPOINTS: "true"` from production K8s manifests. If needed for staging, gate it behind a separate overlay or Kustomize environment. The `server/app.py` guard (`os.getenv`) is correct — the manifest is overriding it unsafely. |

---

### HIGH

#### H-1 — SQLite is incompatible with multi-replica AKS deployment

| Field | Detail |
|-------|--------|
| **Severity** | High |
| **Component** | `server/utils/database.py`, `server/Dockerfile` (line 20–22), `k8s/server-deployment.yaml` |
| **Impact** | SQLite is an embedded, file-based database with a single-writer lock. The DB file is baked into the Docker image (`COPY data/tailspin-toys.db`), so every pod gets an independent copy. Scaling `replicas > 1` causes data divergence — writes on one pod are invisible to others. Even at `replicas: 1`, pod restarts lose all writes because the data directory is ephemeral. |
| **Recommendation** | **Short-term:** Mount a PersistentVolumeClaim (PVC) for `/app/data` with `ReadWriteOnce` access mode and keep `replicas: 1`. **Long-term:** Migrate to PostgreSQL (Azure Database for PostgreSQL Flexible Server) or Azure SQL, which supports concurrent access and multi-replica deployments. See proposed ADR-001 below. |

#### H-2 — Containers run as root

| Field | Detail |
|-------|--------|
| **Severity** | High |
| **Component** | `server/Dockerfile`, `client/Dockerfile` |
| **Impact** | Neither Dockerfile specifies a `USER` directive. Containers run as UID 0 (root). A container escape or application-level vulnerability grants the attacker root privileges inside the container, widening blast radius. This violates CIS Docker Benchmark 4.1 and the Constitution's container security principle. |
| **Recommendation** | Add a non-root user and switch to it after installing dependencies. Example for server: `RUN adduser --disabled-password --no-create-home appuser` then `USER appuser`. For client: `RUN addgroup --system app && adduser --system --ingroup app app` then `USER app`. Also add `securityContext.runAsNonRoot: true` and `readOnlyRootFilesystem: true` (where feasible) in K8s manifests. |

#### H-3 — No PersistentVolume for SQLite data directory

| Field | Detail |
|-------|--------|
| **Severity** | High |
| **Component** | `k8s/server-deployment.yaml`, `server/Dockerfile` |
| **Impact** | The database file is baked into the image. Pod restarts, node drains, or OOM kills discard all runtime data. For a demo/workshop context this may be intentional, but the architecture is production-shaped (AKS, Terraform, monitoring) which creates a false sense of durability. |
| **Recommendation** | Add a PVC volume mount for `/app/data`. Use an init container or startup script to seed from the baked-in copy only when the PVC is empty. |

#### H-4 — AKS API server authorized IP ranges default to empty (unrestricted)

| Field | Detail |
|-------|--------|
| **Severity** | High |
| **Component** | `infra/variables.tf` line 121–125, `infra/modules/aks/main.tf` line 52–53 |
| **Impact** | `api_server_authorized_ip_ranges` defaults to `[]`, meaning the Kubernetes API server is reachable from any IP on the internet. While the code comments acknowledge this risk, the default itself is dangerous — a `terraform apply` without overriding the variable leaves the control plane open. Violates CIS AKS Benchmark 6.6.1. |
| **Recommendation** | There is no safe default CIDR to hardcode, but the variable should include a `validation` block that rejects an empty list when `var.environment == "prod"`, or the `infra/` root should enforce it via a `precondition` on the AKS module call. |

---

### MEDIUM

#### M-1 — No Kubernetes NetworkPolicy — all pods can communicate freely

| Field | Detail |
|-------|--------|
| **Severity** | Medium |
| **Component** | `k8s/` |
| **Impact** | Without NetworkPolicy resources, any pod in the `tail-spin` namespace (or the cluster) can reach any other pod. If the client pod is compromised, it can access the server pod on any port, not just 5100. The AKS cluster has `network_policy = "azure"` enabled in Terraform, so the enforcement engine is present but unused. |
| **Recommendation** | Add a default-deny ingress NetworkPolicy in `tail-spin` namespace, then allow only: client → server:5100, and internet → client:4321 (via LoadBalancer). |

#### M-2 — No PodDisruptionBudget for server or client

| Field | Detail |
|-------|--------|
| **Severity** | Medium |
| **Component** | `k8s/` |
| **Impact** | During AKS node upgrades or maintenance, all pods of a deployment can be evicted simultaneously. With `replicas: 1` today this is unavoidable, but once scaled up the absence of a PDB means zero availability during node drains. |
| **Recommendation** | Add PodDisruptionBudgets (`minAvailable: 1`) for both deployments. This becomes effective once replicas > 1. |

#### M-3 — No K8s securityContext on pod or container specs

| Field | Detail |
|-------|--------|
| **Severity** | Medium |
| **Component** | `k8s/server-deployment.yaml`, `k8s/client-deployment.yaml` |
| **Impact** | Missing `securityContext` means pods run with default privileges. Combined with H-2 (root containers), this allows privilege escalation, writable root filesystem, and capability inheritance. |
| **Recommendation** | Add pod-level and container-level security contexts: `runAsNonRoot: true`, `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true` (with `emptyDir` for temp dirs), `capabilities: { drop: ["ALL"] }`. |

#### M-4 — Middleware proxy forwards all request headers including Host

| Field | Detail |
|-------|--------|
| **Severity** | Medium |
| **Component** | `client/src/middleware.ts` line 21 |
| **Impact** | The middleware blindly copies `context.request.headers` to the upstream request, including `Host`, cookies, and authorization headers from the client's browser. While this is functional, it can cause unexpected routing if the backend inspects the `Host` header, and leaks browser cookies to the backend that may not need them. There is no timeout on the upstream fetch — a hung backend will hold the client connection indefinitely. |
| **Recommendation** | Explicitly allowlist forwarded headers (e.g., `Content-Type`, `Accept`, `Authorization`). Add `AbortController` with a timeout (e.g., 30 s) on the upstream fetch. Consider adding `X-Forwarded-For` and `X-Request-ID` for observability. |

#### M-5 — No structured/JSON logging in Flask backend

| Field | Detail |
|-------|--------|
| **Severity** | Medium |
| **Component** | `server/app.py`, `server/routes/*.py` |
| **Impact** | The Flask app uses default text logging. The Constitution requires structured JSON logs with correlation IDs. Without structured logging, log aggregation in Azure Monitor / Log Analytics is unreliable — parsing free-text logs at scale is fragile and loses context. |
| **Recommendation** | Integrate `python-json-logger` or `structlog`. Add a request-scoped correlation ID (via middleware or `before_request` hook) propagated in `X-Request-ID` headers. Configure Flask's logger to output JSON to stdout. |

#### M-6 — Image registry mismatch between Terraform ACR and K8s/CI manifests

| Field | Detail |
|-------|--------|
| **Severity** | Medium |
| **Component** | `k8s/*.yaml`, `.github/workflows/server-deploy-aks.yml`, `.github/workflows/client-deploy-aks.yml`, `infra/modules/acr/` |
| **Impact** | Terraform provisions an Azure Container Registry (ACR) with private access (`public_network_access_enabled = false`). However, the K8s manifests and the `server-deploy-aks.yml` / `client-deploy-aks.yml` workflows pull images from `ghcr.io` (GitHub Container Registry), not ACR. The `docker-build.yml` workflow pushes to ACR. This means there are two registries in play — one (ACR) locked down with RBAC, and one (GHCR) used for actual deployments. The ACR infrastructure is provisioned but unused by the runtime K8s path. |
| **Recommendation** | Decide on a single registry strategy. If using GHCR for simplicity, remove or repurpose the ACR module. If using ACR for security, update K8s manifests and deploy workflows to reference ACR, and configure the AKS-to-ACR private endpoint. See proposed ADR-002 below. |

#### M-7 — `app.run(debug=True)` in production entry point

| Field | Detail |
|-------|--------|
| **Severity** | Medium |
| **Component** | `server/app.py` line 29 |
| **Impact** | `debug=True` enables the Werkzeug debugger and reloader. While this is inside `if __name__ == '__main__'` (so a production WSGI server like Gunicorn wouldn't trigger it), the Dockerfile's `CMD ["python", "app.py"]` runs the file directly, activating debug mode in containers. The interactive debugger allows arbitrary code execution if reachable. |
| **Recommendation** | Use an environment variable: `app.run(debug=os.getenv('FLASK_DEBUG', 'false').lower() in ('1', 'true'))`. Better yet, use Gunicorn as the production entry point in the Dockerfile: `CMD ["gunicorn", "-b", "0.0.0.0:5100", "app:app"]`. |

---

### LOW

#### L-1 — Single-replica deployments have no HA guarantee

| Field | Detail |
|-------|--------|
| **Severity** | Low |
| **Component** | `k8s/server-deployment.yaml`, `k8s/client-deployment.yaml` |
| **Impact** | Both deployments set `replicas: 1`. Node failure or pod eviction causes downtime. Acceptable for a demo, but inconsistent with the production-grade infrastructure (AKS Standard tier, min 2 nodes, monitoring). |
| **Recommendation** | For production, increase to `replicas: 2` minimum (requires solving H-1 first for the server). Add HorizontalPodAutoscaler. |

#### L-2 — No Ingress controller — client exposed directly via LoadBalancer

| Field | Detail |
|-------|--------|
| **Severity** | Low |
| **Component** | `k8s/client-deployment.yaml` |
| **Impact** | The client is exposed via a `LoadBalancer` Service, which provisions a public Azure Load Balancer per service. This lacks TLS termination, path-based routing, rate limiting, and WAF capabilities. Each LoadBalancer service costs ~$18/month and consumes a public IP. |
| **Recommendation** | Deploy an Ingress controller (e.g., NGINX Ingress or Azure Application Gateway Ingress Controller) with TLS termination via cert-manager. Convert both services to `ClusterIP` and route through Ingress. |

#### L-3 — Terraform state backend storage account name is placeholder

| Field | Detail |
|-------|--------|
| **Severity** | Low |
| **Component** | `infra/backend.tf` line 12 |
| **Impact** | The comment "Update this with your storage account name" suggests the value may be a placeholder. If not updated, `terraform init` will fail or point to the wrong state. |
| **Recommendation** | Document the actual storage account provisioning process. Consider using `-backend-config` flags in CI to inject the value from secrets rather than hardcoding it. |

#### L-4 — `latest` image tag used in K8s manifests

| Field | Detail |
|-------|--------|
| **Severity** | Low |
| **Component** | `k8s/server-deployment.yaml` line 23, `k8s/client-deployment.yaml` line 23 |
| **Impact** | Using `latest` makes deployments non-reproducible. It's unclear which image SHA is running. Rollbacks via `kubectl rollout undo` may pull the same `latest` tag, defeating the purpose. The `imagePullPolicy: Always` compensates partially but adds latency and registry dependency on every pod start. |
| **Recommendation** | Pin images to a specific tag (commit SHA or semantic version). The CI workflows already build tagged images — reference those tags in the manifests via Kustomize or envsubst. |

---

## Architecture Tension Analysis

### 1. SQLite on AKS
**Verdict: Fundamentally incompatible for production multi-replica.**
SQLite is single-writer and file-local. The architecture bakes the DB into the image, losing all writes on pod restart. This is the single biggest architectural risk. See findings H-1 and H-3.

### 2. Middleware Proxy Pattern
**Verdict: Functional but under-hardened.**
The proxy works for local dev and K8s (via service DNS). The service name `tailspin-server.tail-spin.svc.cluster.local:5100` is correctly configured. However, header forwarding, timeout handling, and observability (correlation IDs) are missing. See finding M-4.

### 3. Stateful Backend on K8s
**Verdict: Data loss risk.**
Without a PVC, the backend is effectively stateless from a persistence perspective — writes are lost on restart. This contradicts user expectations of a "real" application. See findings H-1, H-3.

### 4. Terraform/AKS Coupling
**Verdict: Well-structured with appropriate safety guards.**
Module decomposition (networking → monitoring → ACR → AKS → RBAC) follows best practices. `prevent_destroy` lifecycle blocks, provider safety features, and OIDC auth are all in place. The main gap is the unrestricted API server access default (H-4) and the unused ACR (M-6).

### 5. CI/CD Pipeline Safety
**Verdict: Good foundation with one critical gap.**
All workflows have explicit `permissions:` blocks (Constitution Principle II ✓). OIDC auth is used for Azure (no stored secrets ✓). Trivy scanning blocks on HIGH/CRITICAL (Principle IV ✓). Rollback steps exist in `app-deploy.yml` ✓. The critical gap is the debug endpoint enabled in production (C-1) and the Flask debug mode in containers (M-7).

---

## Summary Table

| Severity | Count | IDs |
|----------|-------|-----|
| Critical | 1 | C-1 |
| High | 4 | H-1, H-2, H-3, H-4 |
| Medium | 7 | M-1, M-2, M-3, M-4, M-5, M-6, M-7 |
| Low | 4 | L-1, L-2, L-3, L-4 |

---

## Proposed ADRs

### ADR-001: Migrate from SQLite to PostgreSQL for Production Persistence

**Status:** Proposed

**Context:**
Tailspin Toys currently uses SQLite as its database, with the file baked into the Docker image at build time. This design has several architectural limitations:
1. SQLite supports only a single concurrent writer, preventing horizontal scaling of the server.
2. The database file is ephemeral in Kubernetes — pod restarts lose all data.
3. Multiple replicas each get an independent copy, causing data divergence.
4. SQLite lacks network accessibility, preventing shared access patterns.

The application is deployed to AKS with production-grade infrastructure (Terraform, monitoring, RBAC), but the database choice undermines the reliability guarantees that infrastructure provides.

**Decision Drivers:**
- Need for data durability across pod restarts
- Need for horizontal scaling (replicas > 1) for high availability
- Need for concurrent read/write access
- Existing investment in Azure infrastructure (Terraform modules exist)
- SQLAlchemy is already used, minimizing application-layer migration effort

**Options Considered:**

| Option | Pros | Cons |
|--------|------|------|
| A) SQLite + PVC (ReadWriteOnce) | Minimal change; keeps simplicity | Still single-writer; PVC tied to single node; no HA |
| B) Azure Database for PostgreSQL Flexible Server | Managed; HA; Azure-native; Terraform module available | Monthly cost (~$13/mo for Burstable B1ms); requires connection string management |
| C) PostgreSQL in-cluster (StatefulSet) | No external dependency; lower cost | Operational burden; backup/restore complexity; not managed |
| D) Azure SQL Database | Managed; Azure-native | Higher cost; less natural fit for Python/SQLAlchemy ecosystem |

**Decision:**
Option A as immediate fix (add PVC for data durability with `replicas: 1`). Option B as target state for production (migrate to Azure Database for PostgreSQL Flexible Server).

**Rationale:**
- SQLAlchemy abstracts the database engine; switching from SQLite to PostgreSQL requires only a connection string change and minor dialect adjustments (e.g., `JSON` column type).
- Azure Database for PostgreSQL Flexible Server provides automated backups, point-in-time restore, and optional zone-redundant HA — all managed.
- A new Terraform module (`infra/modules/postgresql/`) follows the existing pattern.
- The staged approach (PVC first, then PostgreSQL) allows incremental risk reduction.

**Consequences:**
- A new Terraform module for PostgreSQL and updates to `server/utils/database.py` to accept `DATABASE_URL` env var
- Connection string stored in Azure Key Vault and injected via K8s Secret
- Migration script needed to seed PostgreSQL from SQLite data
- Monthly infrastructure cost increase (~$13–50/month depending on SKU)

---

### ADR-002: Standardize Container Image Registry on GHCR

**Status:** Proposed

**Context:**
The infrastructure provisions an Azure Container Registry (ACR) with Premium SKU, private network access, geo-replication support, and RBAC integration. However, the actual Kubernetes deployments and the `server-deploy-aks.yml` / `client-deploy-aks.yml` CI workflows pull images from GitHub Container Registry (GHCR) at `ghcr.io/sombaner/tailspin-toystore/`. The `docker-build.yml` workflow pushes to ACR. This creates a split-brain registry situation where:
1. ACR is provisioned and costs money but is not used for runtime pulls.
2. GHCR is used for runtime but lacks the private-network security of ACR.
3. Two sets of images must be kept in sync (or one is stale).

**Decision Drivers:**
- Simplicity: one registry, one set of image references
- Cost: ACR Premium is ~$667/month
- Security: private registry access vs. public GHCR
- Developer experience: GHCR integrates natively with GitHub Actions

**Options Considered:**

| Option | Pros | Cons |
|--------|------|------|
| A) GHCR only | Simple; free for public repos; native GitHub integration | Public images; no private endpoint |
| B) ACR only | Private; Azure-native; existing Terraform | Requires private endpoint setup; adds CI complexity for push auth |
| C) Both (current state) | — | Confusing; wasteful; no clear source of truth |

**Decision:**
Option A (GHCR) for the current workshop/demo scope, with Option B documented as the production migration path.

**Rationale:**
- The project is open-source and uses GHCR already in production paths. ACR's private access benefit is negated because no private endpoint is configured.
- Removing the ACR module (or marking it optional) eliminates unused infrastructure cost.
- For a production deployment requiring private images, the ACR module can be re-enabled with a proper private endpoint and the K8s manifests updated.

**Consequences:**
- Remove or comment out the ACR and RBAC modules from `infra/main.tf` (or gate behind a variable)
- Update `docker-build.yml` to push to GHCR only
- Document ACR as the production-upgrade path in `docs/`

---
_Generated by the `agent: architecture` agent (model `claude-opus-4.6`) on commit `8bb7341a139ead24db3d16e4f941bce7b925bfab` in [run 48542313540](https://github.com/sombaner/tailspin-toystore/actions/runs/48542313540). Owner: @sombaner._
