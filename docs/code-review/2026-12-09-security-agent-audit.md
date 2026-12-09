# Tailspin Toys security review

**Date:** 2026-12-09 · **Status:** fail · **Ready for production:** No  
**Findings:** 1 critical, 6 high, 14 medium, 2 low.

## Scope and review plan

Read-only static review of the repository, prioritizing Flask routes and models, the Astro/Svelte frontend and API proxy, Dockerfiles, Kubernetes, Terraform, and GitHub Actions (including generated agent workflows). The review prioritized five areas:

1. **OWASP access control and insecure design:** cart ownership, payment authorization and integrity, anonymous writes.
2. **OWASP misconfiguration and resource limits:** production debuggers, request validation, abuse resistance.
3. **Zero Trust:** browser-to-edge and pod-to-pod transport, proxy headers, workload identity and cluster access.
4. **Supply chain and CI:** workflow trigger and credential scope, deployment approvals, image scanning and provenance.
5. **OWASP LLM prompt injection, excessive agency and output handling:** PR content, agent tool access, workflow secrets and report publication. No ML model serving or inference path was identified in the app.

Severity reflects the checked-in configuration and stated prerequisites, not a claim about the live deployment. No live services were exercised. GitHub rulesets, environment protections, token scopes, Azure role assignments, installed versions, binary database contents, and image CVEs were not independently verified.

## Critical

### C1 — Secret-bearing reviews execute code from the revision being reviewed

**Locations:** `.github/workflows/agent-review-orchestrator.yml:13,71,112,118,126,132`; `.github/workflows/agent-security-review.yml:56-61,74-79`; `.github/workflows/agent-architecture-review.yml:55-60,72-77`.

**Impact:** Same-repository PR heads are eligible when the Copilot secret is configured. Each reusable workflow checks out the PR head and invokes a composite action from that checkout, passing the Copilot token directly to it. An eligible branch author can replace the action, execute code before any Copilot tool restrictions apply, access the token, and forge the report used by the merge gate. A read-only `GITHUB_TOKEN` does not protect the separate Copilot credential. Fork exclusion limits exposure but does not establish trust in same-repository changes.

**Fix:** Run the review workflow, action, agent definition, and hooks from a protected base revision or an immutable trusted action SHA. Put the candidate tree in a separate read-only data directory; do not execute its actions, hooks, scripts, or configuration. Enforce filesystem and network boundaries outside the model, and do not expose the credential to the process inspecting candidate files except through a narrowly scoped broker. Treat this as a release blocker and rotate the Copilot credential if an untrusted revision ran under this configuration.

## High

### H1 — The production image starts Flask's interactive debugger

**Locations:** `server/app.py:29`; `server/Dockerfile:25`; `client/src/middleware.ts:18-27`.

**Impact:** The deployed entry point binds Flask's development server to all interfaces with `debug=True`, independently of `ENABLE_DEBUG_ENDPOINTS`. Forwarded requests that cause unhandled exceptions can expose debug information. The interactive debugger can execute application-process code if its host and PIN restrictions are overcome; code execution was not verified.

**Fix:** Replace the image entry point with a production WSGI server serving `app:app` with debugging and the reloader disabled. Keep local debug startup separate. Verify production returns a generic error, not a debugger page, on unexpected exceptions.

### H2 — Deployment enables unauthenticated, unbounded memory allocation

**Locations:** `k8s/server-deployment.yaml:28-29,53-54`; `server/app.py:24-26`; `server/routes/debug.py:17,30-45,62-65`; `client/src/pages/index.astro:20`.

**Impact:** The blueprint correctly checks a flag, but the deployment sets it to `true` and the storefront exposes the debug tool. Callers who can reach the client proxy or backend can allocate and retain memory without authentication or a cumulative cap; allocations can exhaust the pod limit and cause repeated restarts. The mutating GET also allows unintended activation.

**Fix:** Exclude the blueprint and frontend tool from production builds and remove the enabling environment variable from deployed manifests. If needed in an isolated test environment, require authenticated operator access, use POST for mutation, and set strict per-request and aggregate quotas. Add a deployment check that the debug routes return 404.

### H3 — Cart-item writes are not scoped to the cart owner

**Locations:** `server/routes/cart.py:110-132,134-152`; `client/src/components/CartPage.svelte:43,60-63,80`; `server/models/cart.py:53,63`.

**Impact:** PUT and DELETE resolve an integer item ID without verifying ownership or active cart state. Anonymous callers can modify or delete other shoppers' items, including items held in checked-out carts, and obtain the affected cart representation. That representation exposes the cart session ID, which other routes accept as a bearer credential; the client also sends it in query strings.

**Fix:** Issue a server-generated opaque session in a `Secure`, `HttpOnly`, `SameSite` cookie, add CSRF protection for writes, and scope all queries and mutations to the authenticated user or verified session plus active cart state. Never return the session credential or put it in URLs, model representations, or logs. Add negative tests with two distinct sessions and a checked-out cart.

### H4 — Storefront and API transport are configured for cleartext

**Locations:** `k8s/client-deployment.yaml:26-27,63-71`; `k8s/server-deployment.yaml:62-69`; `.github/workflows/app-deploy.yml:296`.

**Impact:** The manifest offers an HTTP listener on a load balancer, advertises an HTTP URL, and uses HTTP to the backend. Where reachable, clients or compromised network peers can observe or alter cart credentials, reviews, and checkout data. The checked-in subnet NSG has inbound restrictions, so actual internet reachability is unverified; no TLS terminator or managed ingress is declared here.

**Fix:** Terminate TLS at a managed HTTPS ingress or gateway with certificate rotation, redirect HTTP, and set HSTS after rollout. Keep the storefront service internal to that gateway and use authenticated encryption for the API hop (for example, workload mTLS).

### H5 — Checkout records completed payments without trusted payment confirmation

**Locations:** `server/routes/payments.py:23-60`; `server/models/payment.py:16-23`.

**Impact:** Checkout accepts a payment method and optional last four digits, then marks a payment `completed` and checks out the cart without provider authorization or capture. If consumers treat those records as paid, callers can create false confirmations. The database does not enforce one payment per cart, so concurrent requests can also produce duplicate records.

**Fix:** Disable the checkout endpoint in production until payment verification exists. Use provider-hosted tokenization, calculate totals server-side, create a pending payment, and complete it only after verifying a provider result or signed webhook tied to the amount, currency, and cart. Use a unique idempotency key and an atomic cart transition enforced by database constraints. Keep any simulated mode isolated and explicitly labeled.

### H6 — Direct GHCR deployment bypasses the image vulnerability gate

**Locations:** `.github/workflows/client-deploy-aks.yml:43-51,116-127`; `.github/workflows/server-deploy-aks.yml:43-51,116-127`; `.github/workflows/docker-build.yml:100-129,214-243`.

**Impact:** The direct client and server workflows build, push, and deploy commit-tagged images without a blocking vulnerability scan. The parallel ACR build has an explicit failing step for unsuccessful Trivy scans, but that control does not apply to the GHCR path. This is a release-control gap, not evidence that a particular image contains a CVE.

**Fix:** Make every deployment consume an immutable digest from a scan-required release job. Fail on scanner errors and HIGH/CRITICAL results before deployment, retain the report, and require explicit, time-limited approval for any exception.

## Medium

### M1 — Payment lookup treats a transaction reference as authorization

**Locations:** `server/routes/payments.py:63-80`; `server/models/payment.py:22-23,98-107`.

**Impact:** Anyone with a leaked transaction UUID can view the receipt, including amount, payment method, last four digits, and internal cart/payment IDs. UUIDv4 limits guessing but does not enforce ownership or prevent leakage through URLs, logs, or sharing.

**Fix:** Authorize against the verified session or account that owns the associated cart. Return a minimal receipt and `Cache-Control: no-store`, and omit card metadata and internal IDs unless necessary.

### M2 — The proxy and API do not bound request resource use

**Locations:** `client/src/middleware.ts:18-28`; `server/app.py:13-22`; `server/routes/payments.py:19-25,48-54`; `server/routes/reviews.py:39-45`; `server/routes/cart.py:56-69,110-116`.

**Impact:** The proxy buffers request and response bodies and makes upstream calls without a bounded deadline. Flask has no configured overall JSON body limit; several handlers also assume JSON objects and correctly typed values. Oversized or concurrent requests can consume memory and connections, and malformed input can become uncaught 500s (compounding H1). Cart quantities have no business maximum.

**Fix:** Enforce an endpoint-specific byte cap at ingress, proxy, and Flask; reject oversized bodies before buffering and bound upstream read time and response size. Validate object shape, string lengths, and numeric ranges before ORM calls. Return consistent 400/413/415 responses and apply rate limits to writes.

### M3 — Anonymous review writes permit impersonation and rating manipulation

**Locations:** `server/routes/reviews.py:14-28,32-60,63-72`.

**Impact:** Callers choose the displayed identity and can post repeatedly to influence the rating. Review reads materialize every row, and writes reload all ratings, so spam also increases the cost of legitimate requests.

**Fix:** Use verified identities and a per-account posting policy or moderation, derive the display name server-side, and rate-limit submissions. Paginate reads and use a database aggregate rather than loading all rows.

### M4 — Containers run as root without Kubernetes workload hardening

**Locations:** `server/Dockerfile:1,9-11,24-25`; `client/Dockerfile:1,4-7,12`; `k8s/server-deployment.yaml:20-25`; `k8s/client-deployment.yaml:20-25`; `k8s/namespace.yaml:5-8`.

**Impact:** Neither image declares a non-root user, and neither pod declares a restrictive security context or disables service-account token automount. An application compromise gets unnecessary in-container privileges and potential access to a Kubernetes API credential. This is not equivalent to node root or cluster administrator access.

**Fix:** Use multi-stage images and explicit non-root users. Enforce `runAsNonRoot`, `allowPrivilegeEscalation: false`, `seccompProfile: RuntimeDefault`, `capabilities.drop: ["ALL"]`, and a read-only root filesystem with a narrowly scoped writable data volume for SQLite. Disable token automount on the app pods and enforce the restricted Pod Security standard.

### M5 — No workload network policy isolates the backend

**Locations:** `k8s/server-deployment.yaml:58-69`; `k8s/client-deployment.yaml:26-27`; `infra/modules/aks/main.tf:38-41`; `infra/modules/networking/main.tf:24-32`.

**Impact:** A `ClusterIP` limits direct exposure outside the cluster but does not restrict which pods can call the Flask API. The AKS network-policy engine is enabled, but these manifests define no pod policies. A compromised workload with network reach could bypass frontend controls and directly access the API, including the enabled debug routes.

**Fix:** Apply default-deny ingress and egress policies, allow only the intended client workload to the server's API port, and narrowly allow DNS and required egress. Keep backend authorization and transport authentication independent of network policy.

### M6 — AKS management access is not restricted in Terraform

**Locations:** `infra/terraform.tfvars:30-42`; `infra/modules/aks/main.tf:32-54`; `infra/modules/aks/outputs.tf:28-31`.

**Impact:** The checked-in authorized IP list is empty, there is no private API configuration, and Entra-integrated RBAC and disabled local accounts are not explicitly enforced. This leaves management exposure and credential controls to cloud defaults or out-of-band changes. No unauthenticated API access was established.

**Fix:** Prefer a private API endpoint reachable from trusted runners; otherwise require explicit narrow CIDRs and reject empty production values. Enable Entra-backed RBAC, disable local accounts, remove raw kubeconfig outputs, and scope deployment and diagnostic identities to the necessary namespace and verbs.

### M7 — AKS is configured for an obsolete Kubernetes release

**Locations:** `infra/terraform.tfvars:21-25`; `infra/modules/aks/main.tf:9`.

**Impact:** The committed `1.28.5` target is outside normal Kubernetes/AKS support in December 2026. The desired configuration can block safe upgrades or recreate attempts and does not ensure a supported, security-patched cluster. The live version may differ.

**Fix:** Select a supported GA version in the target region, move through supported upgrade steps, enable a supported patch and node security update channel, and enforce a supported version baseline in CI.

### M8 — Production Azure access is not separated by operation or approval

**Locations:** `.github/workflows/infra-deploy.yml:26-29,132-150,224-261`; `.github/workflows/app-deploy.yml:23-25,34-54`; `.github/workflows/client-deploy-aks.yml:79-101`; `.github/workflows/server-deploy-aks.yml:79-101`; `docs/azure-setup-guide.md:65-72,115-126`.

**Impact:** Infrastructure planning, apply, and manual auto-approved destroy use the same Azure secret identifiers without protected environments in the workflow; the AKS deploy jobs likewise do not declare environment approval. The setup guide recommends subscription-wide Contributor and optionally a repo-wide PR OIDC subject. If adopted, weaker workflow trust or a leaked credential could affect unrelated resources. OIDC avoids stored client secrets but does not narrow these privileges.

**Fix:** Use separate least-privilege identities for planning, apply, deployment, diagnostics, and break-glass destroy. Restrict write access to approved protected environments and trusted refs; remove PR federation for write roles. Scope Azure roles to the target resources, grant `id-token: write` only to jobs that use it, remove unused permissions, and make destroy a separately reviewed operation.

### M9 — Terraform state and deployment plans carry excess credential exposure

**Locations:** `infra/backend.tf:10-15`; `infra/modules/aks/outputs.tf:28-31`; `infra/outputs.tf:35-38`; `.github/workflows/infra-deploy.yml:86,97-102,169-177`; `docs/azure-setup-guide.md:181-200`.

**Impact:** A sensitive output is hidden from normal CLI display, not removed from state or saved plans. This configuration exports raw kubeconfig and uploads binary plans to Actions; such plans can contain cleartext sensitive values. The documented backend role allows storage key access, which is broader than scoped state-blob access.

**Fix:** Remove raw kubeconfig outputs and authenticate on demand with Entra. Configure the backend for direct Entra data-plane authentication (`use_azuread_auth = true` with OIDC), scope the identity to the state container, and disable shared keys after migration. Keep plans in a restricted, short-lived store, pass only the approved plan to apply, and assess and rotate any live credentials exposed in historical state or artifacts.

### M10 — Agent merge gating trusts weakly validated model output

**Locations:** `.github/actions/run-review-agent/action.yml:105,113-122`; `.github/workflows/agent-review-orchestrator.yml:87-93,170-193,201,222-226`.

**Impact:** Review CLI failures can be swallowed, schema checks accept inconsistent status and severity fields, and the gate ultimately relies on the model's `critical` value. The PR path filter also misses standalone changes to client dependency metadata and agent definitions. Untrusted content or tool errors can therefore produce a misleadingly clean or skipped review even once execution is isolated.

**Fix:** Fail the check on agent execution or output errors. Validate exactly one JSON object with exact keys, expected agent identity, nonnegative integer counts, and consistent status; reject missing or oversized reports. Cover package manifests, lockfiles, agent configs, and hooks (or run the required gate on all PRs). Use deterministic scanners and required human review independently of model severity.

### M11 — Mutable build inputs weaken dependency and CI supply-chain guarantees

**Locations:** `server/requirements.txt:1-4`; `server/Dockerfile:1,15`; `client/Dockerfile:1,6`; `.github/workflows/server-deploy-aks.yml:29-44,97-109`; `.github/workflows/client-deploy-aks.yml:29-44,97-109`; `.github/actions/run-review-agent/action.yml:25-28,38-44`.

**Impact:** Python dependencies are unpinned, the frontend image uses `npm install` rather than enforcing the committed lockfile, and deploy actions and base images use mutable tags. Successful checks do not guarantee that subsequent builds or privileged workflow runs execute the same inputs.

**Fix:** Use a hashed Python dependency lock, `npm ci`, reviewed base digests and action commit SHAs, and an exact verified agent CLI version. Automate reviewed updates, SBOM generation, and offline or registry-backed advisory scanning.

### M12 — The alternate deploy path does not bind manifests to the scanned build

**Locations:** `.github/workflows/app-deploy.yml:8-13,39-46,88-101`; `k8s/client-deployment.yaml:23-24`; `k8s/server-deployment.yaml:23-24`.

**Impact:** The ACR-triggered deployment substitutes a registry placeholder, but the current manifests instead contain mutable GHCR `latest` references. A successful upstream scan does not attest the images this path applies, and a restarted pod can pick up a different image under the same tag.

**Fix:** Require the expected successful upstream workflow, trusted source repository/ref, and verified build SHA. Pass the scanned image digests and verify their provenance before manifest rendering; reject unresolved, unexpected-registry, or tag-only image references at deployment admission.

### M13 — Proxy forwards untrusted headers across the service boundary

**Locations:** `client/src/middleware.ts:9-22,25-35`.

**Impact:** A substring match over the entire URL is used for routing, and every request/response header is copied. This carries caller-controlled `Host` and forwarding headers plus unrelated credentials into Flask and can expose unintended upstream response headers. The upstream origin is configured, not directly caller-controlled; arbitrary-destination SSRF was not established.

**Fix:** Match the parsed pathname against the `/api/` prefix, construct the URL from a validated fixed origin, and allowlist request and response headers. Drop hop-by-hop and caller-supplied forwarding/host headers, generate trusted forwarding metadata where required, and reject or explicitly validate redirects rather than automatically following them.

### M14 — Dormant test-improver has excessive authority if reactivated

**Locations:** `.github/workflows/daily-test-improver.lock.yml:23-28,46-64,75-93,301-303,387-391`.

**Impact:** The agent is designed to read untrusted issues and repository content with a directly available write-scoped GitHub token and push, file deletion, and repository mutation tools. Prompt injection could induce durable repository changes if the agent were re-enabled for execution. The current hard-coded stop date has passed, and the safety step exits before agent invocation, so this is a reactivation risk, not an active write path.

**Fix:** Remove the dormant workflow or migrate it before reactivation. Keep the analysis job read-only with constrained network and tools, and allow only a dedicated publisher to open a review-required PR from a validated test-only patch. Block changes to workflow, agent, and deployment files through that publisher.

## Low

### L1 — Public responses lack centrally enforced browser hardening

**Locations:** `client/src/layouts/Layout.astro:14-19`; `client/src/middleware.ts:7-12,31-35`.

**Impact:** The reviewed application path has no enforced CSP or framing, MIME-sniffing, and referrer policy. This removes defense in depth for future script injection and allows storefront framing unless an external edge adds protection. No stored XSS was demonstrated.

**Fix:** Set CSP (including `frame-ancestors`) with allowances for Astro/Svelte assets, `X-Content-Type-Options: nosniff`, and a restrictive `Referrer-Policy` at the HTTPS edge or in centralized middleware. Validate CSP in report-only mode before enforcement.

### L2 — Weak security telemetry and overbroad diagnostic artifacts

**Locations:** `server/app.py:13-22`; `client/src/middleware.ts:36-38`; `.github/workflows/sre-aks-postdeploy-health.yml:54-66,97-103`; `.github/actions/run-review-agent/action.yml:105,124-129`.

**Impact:** The reviewed request path does not establish structured, correlated security logging. Meanwhile, SRE and review jobs collect raw logs as artifacts, which can spread internal diagnostics or sensitive values if they enter output. No credential in a published artifact was verified.

**Fix:** Generate trusted request IDs and log structured, redacted events for authorization failures, suspicious writes, and resource-limit rejections. Do not log cart credentials or payment details. Upload only minimal, redacted diagnostics on failure to restricted storage; keep raw agent transcripts out of routine artifacts and sanitize model-generated Markdown before public publication.

## Controls observed and priority

- Application routes reviewed use SQLAlchemy ORM lookups and allowlisted sorting; no raw-SQL injection was identified. Svelte review content is rendered as text, and no permissive Flask CORS registration was found. Neither observation substitutes for authorization.
- The debug blueprint is off by default in code, but that default is overridden by the deployment manifest. Pods have resource limits and probes, but those do not prevent debug-driven exhaustion. Terraform disables public ACR network access and ACR admin access; the direct GHCR release path still requires its own controls.
- **Block promotion** until the agent trust boundary, production debug exposure, and cart ownership checks are fixed. Require TLS, verified payment completion (or disable checkout), and scan-gated deploys before serving real users.
