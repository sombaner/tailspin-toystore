# Architecture Review Report — Tailspin Toys

**Date:** 2026-12-10  
**Agent:** se-system-architecture-reviewer  
**Scope:** server/, client/src/middleware.ts, k8s/, infra/, Dockerfiles, .github/workflows/  
**Pillars Applied:** Security, Reliability, Operational Excellence  

---

## Executive Summary

The Tailspin Toys platform has solid infrastructure-as-code foundations (Terraform modules with OIDC auth, lifecycle guards, and tagging) and reasonable K8s manifests (resource limits, health probes). However, **two critical findings** — debug endpoints enabled in the production K8s manifest and Flask running with `debug=True` — present immediate risk. Several high-severity gaps exist around data-tier scalability (SQLite on AKS), container hardening, observability, and Kubernetes defense-in-depth.

---

## Context Analysis

| Attribute | Value |
|-----------|-------|
| System type | Traditional Web App (Flask API + Astro/Svelte frontend) |
| Deployment target | AKS (Azure Kubernetes Service) |
| Data store | SQLite (file-based, baked into Docker image) |
| Scale profile | Demo/workshop, but deployed to production AKS |
| Primary concerns | Security, Reliability, Operational Excellence |

---

## Findings

### FINDING-01 · Debug Endpoints Enabled in Production K8s Manifest

| Field | Value |
|-------|-------|
| **Severity** | Critical |
| **Component** | `k8s/server-deployment.yaml`, `server/routes/debug.py` |
| **Pillar** | Security |

**Description:**  
The server K8s deployment manifest sets `ENABLE_DEBUG_ENDPOINTS=true`. This activates `/api/debug/leak` — an endpoint that intentionally allocates and retains memory, capable of causing OOM kills in production. Any HTTP client with network access can invoke it without authentication.

**Impact:**  
Denial-of-service via unbounded memory allocation; potential information disclosure through debug surface area.

**Recommendation:**  
- Set `ENABLE_DEBUG_ENDPOINTS` to `"false"` (or remove the env var) in `k8s/server-deployment.yaml`.
- If debug endpoints are needed for staging, use a separate overlay/environment-specific manifest.

---

### FINDING-02 · Flask Debug Mode Enabled in Production Entrypoint

| Field | Value |
|-------|-------|
| **Severity** | Critical |
| **Component** | `server/app.py:29` |
| **Pillar** | Security |

**Description:**  
`app.run(host='0.0.0.0', debug=True, port=5100)` is the entrypoint used by the Docker CMD. Flask's debug mode enables the interactive debugger (Werkzeug), which allows arbitrary code execution on the server if the debugger pin is known or brute-forced.

**Impact:**  
Remote code execution risk; stack traces and internal state exposed to end users.

**Recommendation:**  
- Change to `debug=False` or use an environment variable: `debug=os.getenv('FLASK_DEBUG', 'false').lower() in ('1', 'true')`.
- For production containers, use a production WSGI server (gunicorn, waitress) instead of `app.run()`.

---

### FINDING-03 · SQLite as Production Database on AKS

| Field | Value |
|-------|-------|
| **Severity** | High |
| **Component** | `server/utils/database.py`, `server/Dockerfile` |
| **Pillar** | Reliability |

**Description:**  
The backend uses a file-based SQLite database that is baked into the Docker image at build time (`COPY data/tailspin-toys.db /app/data/`). On AKS:
- Data is ephemeral — pod restarts lose all writes.
- Multiple replicas would each have their own independent copy, causing data divergence.
- SQLite does not support concurrent writers.

**Impact:**  
Data loss on every pod restart; scaling `replicas > 1` causes split-brain state; write contention under any concurrent load.

**Recommendation:**  
- For production: migrate to Azure Database for PostgreSQL Flexible Server or Azure SQL.
- For demo/workshop: document the limitation; set `replicas: 1` with a `strategy.type: Recreate` and mount a PersistentVolumeClaim for the data directory.
- See **Proposed ADR-001** below.

---

### FINDING-04 · No Structured Logging or Correlation IDs

| Field | Value |
|-------|-------|
| **Severity** | High |
| **Component** | `server/` (all routes), `client/src/middleware.ts` |
| **Pillar** | Operational Excellence |

**Description:**  
The Flask backend uses no logging framework — no `import logging`, no structured JSON output, no request correlation IDs. The middleware proxy logs errors with `console.error` without correlation context. The Constitution mandates structured JSON logs with correlation IDs (Principle V).

**Impact:**  
Incidents cannot be traced across the client proxy → backend boundary; Application Insights integration (deployed via Terraform) receives no structured telemetry from the application layer; mean-time-to-resolution increases significantly.

**Recommendation:**  
- Add Python `logging` with a JSON formatter (e.g., `python-json-logger`).
- Generate or propagate a `X-Request-ID` / `X-Correlation-ID` header in middleware.ts and Flask routes.
- Integrate `opencensus-ext-azure` or `opentelemetry-sdk` to push traces to Application Insights.

---

### FINDING-05 · Containers Run as Root

| Field | Value |
|-------|-------|
| **Severity** | High |
| **Component** | `server/Dockerfile`, `client/Dockerfile` |
| **Pillar** | Security |

**Description:**  
Neither Dockerfile specifies a `USER` directive. Both containers run as root by default. The K8s manifests also have no `securityContext` with `runAsNonRoot: true`.

**Impact:**  
If a container is compromised, the attacker has root privileges inside the container, increasing the blast radius of any escape or privilege-escalation vulnerability.

**Recommendation:**  
- Server Dockerfile: add `RUN useradd -r appuser && chown -R appuser /app` and `USER appuser`.
- Client Dockerfile: add `USER node` (the `node` user exists in the base image).
- K8s manifests: add `securityContext: { runAsNonRoot: true, readOnlyRootFilesystem: true, allowPrivilegeEscalation: false }`.

---

### FINDING-06 · No Kubernetes NetworkPolicy or PodDisruptionBudget

| Field | Value |
|-------|-------|
| **Severity** | High |
| **Component** | `k8s/` |
| **Pillar** | Reliability / Security |

**Description:**  
No `NetworkPolicy` resources exist. Any pod in the cluster can reach any other pod. No `PodDisruptionBudget` is defined, so voluntary disruptions (node upgrades, autoscaler drain) can terminate all pods simultaneously.

The AKS Terraform module correctly enables `network_policy = "azure"`, but no policies are deployed to use it.

**Impact:**  
- Lateral movement: a compromised pod can reach the server API without restriction.
- Availability: cluster maintenance can cause full outage.

**Recommendation:**  
- Add a `NetworkPolicy` allowing client → server on port 5100 only; deny all other ingress to server pods.
- Add a `PodDisruptionBudget` with `minAvailable: 1` for both deployments.

---

### FINDING-07 · Client Dockerfile Uses Broad COPY and No Multi-Stage Build

| Field | Value |
|-------|-------|
| **Severity** | Medium |
| **Component** | `client/Dockerfile` |
| **Pillar** | Security / Operational Excellence |

**Description:**  
`COPY . .` copies the entire client directory (including source, test files, potentially `.env` files) into the image. The build happens inside the final image, leaving `devDependencies`, build tooling, and source maps in the production image. There is a `.dockerignore` file, but no multi-stage build separates build from runtime.

**Impact:**  
Larger attack surface; larger image size; risk of leaking development artifacts.

**Recommendation:**  
Use a multi-stage build: build stage installs all deps and runs `npm run build`; runtime stage copies only `dist/`, `node_modules` (production), and `package.json`.

---

### FINDING-08 · No TLS Termination or Ingress Controller

| Field | Value |
|-------|-------|
| **Severity** | Medium |
| **Component** | `k8s/client-deployment.yaml` |
| **Pillar** | Security |

**Description:**  
The client Service is `type: LoadBalancer`, exposing port 80 directly. There is no Ingress resource, no TLS certificate, and no HTTPS. Traffic between users and the application travels in plaintext.

**Impact:**  
Data in transit is unencrypted; session tokens and user data can be intercepted.

**Recommendation:**  
- Deploy an Ingress controller (e.g., NGINX Ingress or Azure Application Gateway Ingress Controller).
- Use cert-manager with Let's Encrypt for automated TLS.
- Change client Service to `ClusterIP` and route through the Ingress.

---

### FINDING-09 · AKS API Server Unrestricted by Default

| Field | Value |
|-------|-------|
| **Severity** | Medium |
| **Component** | `infra/variables.tf`, `infra/modules/aks/variables.tf` |
| **Pillar** | Security |

**Description:**  
`api_server_authorized_ip_ranges` defaults to `[]` (empty), meaning the Kubernetes API server is accessible from any IP on the internet. The code comments acknowledge this risk but do not enforce a non-empty default.

**Impact:**  
Increased attack surface on the K8s control plane; CIS AKS Benchmark 6.6.1 violation.

**Recommendation:**  
- For production, set a non-empty default or add a Terraform validation that rejects `[]` when `var.environment == "prod"`.
- Document required CI/CD egress IPs.

---

### FINDING-10 · Middleware Proxy Has No Timeout, Retry, or Circuit Breaker

| Field | Value |
|-------|-------|
| **Severity** | Medium |
| **Component** | `client/src/middleware.ts` |
| **Pillar** | Reliability |

**Description:**  
The Astro middleware proxies API requests with a bare `fetch()` call — no timeout, no retry logic, no circuit breaker. If the backend is slow or down, every client request will hang until the runtime's default TCP timeout (often 2+ minutes).

**Impact:**  
Cascading failures: a slow backend causes all frontend SSR requests to pile up, exhausting Node.js event-loop capacity and causing full frontend outage.

**Recommendation:**  
- Add `AbortController` with a reasonable timeout (e.g., 10 seconds).
- Return a user-friendly error page on timeout.
- Consider a lightweight circuit breaker for sustained backend failures.

---

### FINDING-11 · `latest` Tag Used as Default in K8s Manifests

| Field | Value |
|-------|-------|
| **Severity** | Medium |
| **Component** | `k8s/server-deployment.yaml`, `k8s/client-deployment.yaml` |
| **Pillar** | Reliability |

**Description:**  
Manifests reference `:latest` as the image tag. While the deploy workflows (`server-deploy-aks.yml`, `client-deploy-aks.yml`) substitute with `${{ github.sha }}`, the base manifests in the repo still use `:latest`. Manual `kubectl apply` or the `app-deploy.yml` workflow (which uses `sed` for ACR substitution but does not pin tags) may deploy unpinned images.

**Impact:**  
Non-reproducible deployments; rollback may pull a different image; cache-based stale pulls.

**Recommendation:**  
- Use commit SHA or semantic version tags in all deployment paths.
- Add `imagePullPolicy: IfNotPresent` only with pinned tags; keep `Always` with `:latest` as a fallback.

---

### FINDING-12 · No Production WSGI Server

| Field | Value |
|-------|-------|
| **Severity** | Medium |
| **Component** | `server/Dockerfile`, `server/app.py` |
| **Pillar** | Reliability / Operational Excellence |

**Description:**  
The server Dockerfile runs `python app.py`, which uses Flask's built-in development server. This server is single-threaded, not designed for production traffic, and explicitly warns against production use.

**Impact:**  
Poor throughput under concurrent load; no worker management, graceful shutdown, or process supervision.

**Recommendation:**  
Use gunicorn: `CMD ["gunicorn", "--bind", "0.0.0.0:5100", "--workers", "4", "app:app"]`. Add `gunicorn` to `requirements.txt`.

---

### FINDING-13 · Database File Baked into Docker Image

| Field | Value |
|-------|-------|
| **Severity** | Low |
| **Component** | `server/Dockerfile` |
| **Pillar** | Reliability |

**Description:**  
The Dockerfile copies `data/tailspin-toys.db` into the image. Every deployment starts with the same seed data, discarding any runtime writes. This is acceptable for a demo but should be documented.

**Impact:**  
Confusion about data persistence in deployed environments.

**Recommendation:**  
Add a prominent comment in the Dockerfile and README noting this is demo-only behavior. For durable data, mount a PVC or use an external database.

---

### FINDING-14 · Terraform State Backend Has Hardcoded Storage Account Name

| Field | Value |
|-------|-------|
| **Severity** | Low |
| **Component** | `infra/backend.tf` |
| **Pillar** | Operational Excellence |

**Description:**  
`storage_account_name = "sttfstateprod"` is hardcoded. Terraform backends do not support variables, so this is a known limitation, but it creates friction when forking or moving to a different environment.

**Impact:**  
Low — standard Terraform constraint, but reduces portability.

**Recommendation:**  
Use `-backend-config` flags in CI to override per-environment. Document the setup requirement.

---

## Findings Summary

| # | Severity | Component | Finding |
|---|----------|-----------|---------|
| 01 | **Critical** | k8s/server-deployment.yaml | Debug endpoints enabled in production |
| 02 | **Critical** | server/app.py | Flask debug mode on in production |
| 03 | High | server/utils/database.py | SQLite as production database on AKS |
| 04 | High | server/, middleware.ts | No structured logging or correlation IDs |
| 05 | High | Dockerfiles | Containers run as root |
| 06 | High | k8s/ | No NetworkPolicy or PodDisruptionBudget |
| 07 | Medium | client/Dockerfile | Broad COPY, no multi-stage build |
| 08 | Medium | k8s/client-deployment.yaml | No TLS / Ingress controller |
| 09 | Medium | infra/variables.tf | AKS API server unrestricted by default |
| 10 | Medium | middleware.ts | No timeout/retry in API proxy |
| 11 | Medium | k8s/ manifests | `latest` tag used as default |
| 12 | Medium | server/Dockerfile | No production WSGI server |
| 13 | Low | server/Dockerfile | DB file baked into image |
| 14 | Low | infra/backend.tf | Hardcoded storage account name |

**Totals:** Critical: 2 · High: 4 · Medium: 6 · Low: 2

---

## Positive Observations

- **Terraform IaC is well-structured:** Modular layout (networking, AKS, ACR, monitoring, RBAC), `common_tags`, lifecycle guards, `prevent_destroy`, variable validations with helpful error messages.
- **OIDC authentication throughout:** Provider, backend, and all workflows use OIDC — no service principal secrets.
- **K8s manifests have resource limits and health probes** on both deployments.
- **Workflow permissions are explicit** on deploy workflows with least-privilege scoping.
- **AKS network policy plugin is enabled** in Terraform (`network_policy = "azure"`), providing the foundation for NetworkPolicy enforcement.
- **Debug endpoints are gated** behind an environment variable — the mechanism is correct; only the K8s manifest value is wrong.

---

## Proposed ADRs

### ADR-001: Migrate from SQLite to a Managed Database for Production

**Status:** Proposed  
**Date:** 2026-12-10  
**Context:**  
The Tailspin Toys backend uses SQLite (`data/tailspin-toys.db`) for all data persistence. The database file is baked into the Docker image at build time. This architecture has the following constraints on AKS:

1. **Ephemeral storage:** Pod restarts or rescheduling lose all runtime data.
2. **Single-writer limitation:** SQLite does not support concurrent write access, preventing horizontal scaling (`replicas > 1`).
3. **No replication:** No read replicas, no failover, no backup mechanism.

The Terraform infrastructure already provisions Azure resources (ACR, AKS, monitoring) but includes no managed database.

**Decision Drivers:**
- Production reliability requires data durability across pod lifecycle events.
- Scaling the backend requires a database that supports concurrent connections.
- The Constitution mandates infrastructure defined in Terraform (Principle I).

**Options Considered:**

| Option | Pros | Cons |
|--------|------|------|
| A) Azure Database for PostgreSQL Flexible Server | Fully managed, HA, auto-backup, Terraform-native, standard SQL | Monthly cost (~$50+ for smallest tier), migration effort |
| B) SQLite with PersistentVolumeClaim | Minimal code change, works for single-replica | Still single-writer, PVC ties pod to a node, no HA |
| C) Azure SQL Database | Fully managed, familiar SQL Server, geo-replication | Higher cost, SQL Server licensing |
| D) Keep SQLite (demo only) | Zero effort | Not production-viable |

**Decision:**  
**Option A (PostgreSQL Flexible Server)** is recommended for any production deployment. For the current demo/workshop use case, **Option B (SQLite + PVC)** is acceptable as an interim step with `replicas: 1` and clear documentation that this is not production-grade.

**Consequences:**
- A new Terraform module (`infra/modules/database/`) must be created for PostgreSQL.
- `server/utils/database.py` must be updated to support a PostgreSQL connection string via environment variable.
- K8s manifests need a Secret or ExternalSecret for the database connection string.
- Migration scripts should be added for schema creation (currently implicit via SQLAlchemy `create_all`).

---

### ADR-002: Adopt a Production WSGI Server and Disable Flask Debug Mode

**Status:** Proposed  
**Date:** 2026-12-10  
**Context:**  
The Flask backend runs using the built-in development server (`app.run(debug=True)`), which is single-threaded, has no worker management, and exposes the Werkzeug interactive debugger. This is explicitly unsuitable for production per Flask's own documentation.

**Decision Drivers:**
- Security: the interactive debugger enables remote code execution.
- Reliability: the dev server cannot handle concurrent requests efficiently.
- The Constitution requires container security (Principle IV).

**Options Considered:**

| Option | Pros | Cons |
|--------|------|------|
| A) Gunicorn with sync workers | Battle-tested, simple config, multiprocess | Unix-only (fine for Linux containers) |
| B) Gunicorn with gevent workers | High concurrency for I/O-bound workloads | Additional dependency, more complex debugging |
| C) Waitress | Cross-platform, pure Python | Fewer production references in Flask ecosystem |

**Decision:**  
**Option A (Gunicorn with sync workers)** — it is the Flask-recommended production server, well-documented, and sufficient for the expected load.

**Consequences:**
- Add `gunicorn` to `server/requirements.txt`.
- Change Dockerfile CMD to `CMD ["gunicorn", "--bind", "0.0.0.0:5100", "--workers", "4", "--timeout", "120", "app:app"]`.
- Set `debug=False` in `app.py` or remove the `debug` parameter (gunicorn ignores it).
- Retain `app.run()` gated behind `if __name__ == '__main__'` for local development only.

---

### ADR-003: Implement Kubernetes Network Policies and Pod Security

**Status:** Proposed  
**Date:** 2026-12-10  
**Context:**  
The AKS cluster has the Azure network policy plugin enabled, but no `NetworkPolicy` resources are deployed. All pods can communicate freely. Containers run as root with no security context restrictions.

**Decision Drivers:**
- Zero Trust principle: least-privilege network access.
- CIS AKS Benchmark compliance.
- Blast radius reduction for compromised containers.

**Decision:**  
Deploy `NetworkPolicy` resources to restrict traffic:
- Server pods: allow ingress only from client pods on port 5100.
- Client pods: allow ingress from the LoadBalancer on port 4321; allow egress to server pods on port 5100.
- Default deny-all ingress policy for the namespace.

Add `securityContext` to all pod specs:
```yaml
securityContext:
  runAsNonRoot: true
  readOnlyRootFilesystem: true
  allowPrivilegeEscalation: false
```

**Consequences:**
- New K8s manifest files: `k8s/network-policies.yaml`, updates to existing deployment manifests.
- Dockerfiles must be updated to run as non-root users.
- SQLite writes require a writable volume mount at `/app/data` (use `emptyDir` or PVC).

---

## Architecture Diagram (Logical)

```
┌─────────────────────────────────────────────────────┐
│  AKS Cluster (tail-spin namespace)                  │
│                                                     │
│  ┌──────────────┐    HTTP/5100    ┌──────────────┐  │
│  │ tailspin-    │◄──────────────►│ tailspin-    │  │
│  │ client       │  (middleware    │ server       │  │
│  │ (Astro/Node) │   proxy)       │ (Flask)      │  │
│  └──────┬───────┘                └──────┬───────┘  │
│         │                               │          │
│    LoadBalancer:80                  SQLite (local)  │
│         │                          ⚠ ephemeral     │
└─────────┼───────────────────────────────────────────┘
          │
     Users (HTTP, no TLS ⚠)
```

---

*Report generated by se-system-architecture-reviewer agent.*
