# Tailspin Toys security review

**Not ready for production.** 1 critical, 9 high, 13 medium, 5 low. The first priority is to disable the vulnerable documentation publisher. Disable both Flask debug mechanisms in deployed workloads, then enforce cart ownership and close the production credential and image-release gaps.

## Scope and review plan

Read-only static review of the repository snapshot, with emphasis on `server/`, `client/src/`, `k8s/`, `infra/`, both Dockerfiles, and active GitHub Actions workflows, including generated lock workflows and the local review action. Also examined dependency and development-agent configuration, operational scripts, documentation, and tests relevant to the security controls. The nested `backup/` workflow is not an active GitHub Actions workflow.

1. **OWASP access control and integrity:** Trace cart, review, checkout, and payment operations from browser to database and check authorization at the object boundary.
2. **OWASP input handling and data protection:** Review proxy routing, request and response handling, injection sinks, public endpoints, and diagnostic data.
3. **Zero Trust deployment:** Check TLS, workload and control-plane isolation, credentials and state, artifact provenance, and container privilege.
4. **CI/CD and OWASP LLM security:** Compare GitHub token and OIDC permissions with job duties; trace untrusted revisions, issue content, and model outputs across execution and publication boundaries.

This review did not run repository scripts, deploy workloads, exercise attack paths, query live GitHub/Azure settings, or perform a live dependency/image scan. Severity reflects the checked-in configurations and stated prerequisites, not a claim that a live environment was compromised.

## Critical

### C01 | Critical | Update Docs interprets model output as shell code in a write-enabled job

**Evidence:** `.github/workflows/update-docs.lock.yml:683`, `:1105-1111`, `:1131`, `:1186`, `:1234`. The publisher takes the model's PR title from structured output and interpolates it into a shell command via `execSync`. The preceding URL and markup sanitizer does not make text safe for a shell. The model reads repository-controlled data and has access to issue and PR discussion content (`:134-139`, `:412`).

**Impact:** When the model produces a crafted title alongside a usable documentation patch, the publish job can execute unintended commands with repository write permissions. This crosses the boundary from untrusted model output to privileged execution; it does not require compromising the model host or directly editing the publisher. Effects depend on the job token and branch rules; Azure access or protected-branch bypass is not established.

**Fix:** Disable the generated workflow until fixed. Upgrade or correct the workflow generator and regenerate the lock workflow. Use a fixed commit message and invoke Git through `execFileSync` or `spawn` with an argument array and no shell. Use the title only as typed API data. Enforce a documentation-only patch path allowlist before applying changes, and support publishing only to an unprotected automation branch as a draft PR.

## High

### H01 | High | Flask's interactive debugger is enabled in the shipped server

**Evidence:** `server/app.py:24-29`, `server/Dockerfile:25`, `client/src/middleware.ts:18-34`. The image starts `app.py`, which always binds to all interfaces with `debug=True`. This is separate from the flag that controls the diagnostic blueprint. The proxy forwards backend error responses to clients.

**Impact:** Unhandled API exceptions can expose debug tracebacks and application internals. An exposed interactive debugger also creates a code-execution risk if debugger protections are defeated; a PIN bypass was not verified.

**Fix:** Launch a production WSGI server with debug mode and the reloader disabled. Keep any debug server loopback-only in a separate local development command. Return generic 500 responses and retain sanitized exception details in restricted logs.

### H02 | High | Production enables an unauthenticated memory-exhaustion endpoint

**Evidence:** `k8s/server-deployment.yaml:25-29`, `server/app.py:24-26`, `server/routes/debug.py:17`, `:30-45`, `client/src/middleware.ts:10-27`. The Flask flag defaults off, but the AKS manifest sets it true. The handler accepts state-changing GET and POST requests and retains caller-sized allocations without a request or cumulative cap. The public client proxy does not exclude it.

**Impact:** A remote caller can exhaust the API pod's memory and interrupt other users' requests. The pod's memory limit bounds the container, not the operation.

**Fix:** Remove the flag from production manifests and explicitly deny debug routes on the public proxy. Use the tool only in isolated, non-production deployments with operator authorization, POST-only mutation, strict allocation limits, and automatic cleanup.

### H03 | High | Cart mutations have no ownership check and disclose cart session IDs

**Evidence:** `server/routes/cart.py:36-41`, `:97-131`, `:134-152`, `server/models/cart.py:61-67`, `server/routes/payments.py:23-38`, `client/src/components/CartPage.svelte:25-43`, `:80`. Update and delete load an item by integer ID alone and return its parent cart, including `sessionId`. Cart lookup and checkout trust that caller-supplied value, which is also stored in browser storage and sent in URLs.

**Impact:** An unauthenticated caller can alter or delete another cart's items, including items on a checked-out cart. The response exposes the session ID used for other cart operations and checkout. URL delivery also puts session IDs at risk of appearing in access logs.

**Fix:** Issue a server-generated session in a `Secure`, `HttpOnly`, appropriately `SameSite` cookie, or use an authenticated user identity. Enforce CSRF protection for cookie-authenticated mutations. Scope every cart and item query to the verified owner and require active cart status for mutation and checkout. Stop returning or logging session credentials, remove them from URLs, and invalidate old identifiers.

### H04 | High | The public checkout path and backend hop are both plaintext by default

**Evidence:** `k8s/client-deployment.yaml:25-27`, `:59-71`, `client/src/components/CheckoutForm.svelte:31-40`, `.github/workflows/app-deploy.yml:183-184`, `:296`. The supplied public LoadBalancer is HTTP-only, and Astro uses HTTP to reach Flask. No TLS terminator is declared in this deployment.

**Impact:** On-path observers can read cart credentials and checkout metadata or alter requests and responses. The UI collects card last four, not full PAN or CVV.

**Fix:** Put the public endpoint behind a managed HTTPS ingress or gateway with certificate renewal. Prevent direct plaintext access, redirect HTTP where needed, and enable HSTS after verifying HTTPS coverage. Use authenticated TLS between Astro and Flask, with upstream identity verification.

### H05 | High | The revision under review supplies the code that runs with a Copilot secret

**Evidence:** `.github/workflows/agent-review-orchestrator.yml:70-74`, `:106-132`, `.github/workflows/agent-security-review.yml:56-79`, `.github/workflows/agent-architecture-review.yml:55-77`, `.github/actions/run-review-agent/action.yml:62-95`. Both workflows check out the review head, then invoke a local composite action from that checkout with the token. The tool policy is not a read-only filesystem or network boundary.

**Impact:** For a token-bearing same-repository PR, changes under review can replace the action before any CLI restrictions apply. They could access the secret or falsify the review. Forks are skipped by the checked-in orchestrator; this is not a claim that ordinary fork PRs receive secrets.

**Fix:** Load the launcher, agent definitions, and configuration from a trusted pinned revision separate from the reviewed tree. Mount the reviewed source read-only as data and disable its hooks, agent configuration, and MCP discovery. Enforce egress and filesystem restrictions outside the CLI, allow writes only to a dedicated output mount, and use a short-lived, minimally scoped model credential. Pass validated commit IDs and keep filenames and diffs in a clearly delimited data channel.

### H06 | High | The legacy coverage agent reads untrusted issues with direct repository write tools

**Evidence:** `.github/workflows/daily-test-improver.lock.yml:23-32`, `:110`, `:387-390`; source: `.github/workflows/daily-test-improver.md:12-15`, `:82`. The scheduled agent searches for a planning issue and reads its comments. Its job token has `actions`, `contents`, `issues`, and `pull-requests` write permissions, and the tool list includes direct file and Git writes.

**Impact:** Instructions embedded in issue or PR content can influence automated repository writes, issue changes, or misleading PRs. Prompt-only restrictions do not constrain the credential. The extent of writes depends on repository rules.

**Fix:** Run model reasoning with a read-only repository token and remove direct Git push, write-capable MCP, and unused Actions write access. Use a separate publisher to validate a bounded patch against allowed test paths and open a draft PR. Bind planning input to a maintainer-controlled issue ID and verify commenter identity before treating a comment as an approval.

### H07 | High | Production OIDC identities and jobs are not separated by privilege

**Evidence:** `.github/workflows/infra-deploy.yml:26-29`, `:48-52`, `:130-149`, `:224-241`, `.github/workflows/server-deploy-aks.yml:77-101`, `.github/workflows/client-deploy-aks.yml:77-101`, `.github/workflows/sre-aks-postdeploy-health.yml:20-33`, `docs/azure-setup-guide.md:65-73`, `:115-120`. Jobs reuse the same configured client ID for plan, apply, destroy, deployment, and health checks. The identified mutation jobs lack a protected environment binding, and manual apply/destroy conditions do not independently require the default branch. Setup docs recommend optional PR federation on the same app that they grant subscription `Contributor`.

**Impact:** If provisioned as documented, a job that can mint a matching OIDC assertion receives Azure rights far beyond its purpose. PR federation widens the set of jobs that can use that identity. Exact cloud grants and active federated subjects were not inspected.

**Fix:** Remove PR federation for privileged identities. Use separate scoped identities for plan, apply, registry push, AKS deployment, and health. Use namespace-scoped deployment and diagnostic RBAC, preprovision the namespace, and bind production mutation and destroy jobs to protected environments with restricted refs and required reviewers. Give only the jobs that authenticate `id-token: write`.

### H08 | High | Active deployment paths bypass image scanning and immutable image selection

**Evidence:** `.github/workflows/client-deploy-aks.yml:42-51`, `:65-67`, `:119-122`; `.github/workflows/server-deploy-aks.yml:42-51`, `:65-67`, `:119-122`; `.github/workflows/docker-build.yml:99-131`, `:213-245`; `.github/workflows/app-deploy.yml:39-42`, `:88-101`, `:112-121`; `k8s/client-deployment.yaml:23-24`, `k8s/server-deployment.yaml:23-24`.

**Impact:** The ACR path has a blocking HIGH/CRITICAL check, but the component workflows push and deploy GHCR images without it. Their commit-SHA tags are still mutable registry references. The general deploy path can also apply checked-in GHCR `latest` references; its ACR substitution does not match those manifests. A scan success therefore does not attest to the bytes AKS loads, and a restart can pull an unreviewed replacement.

**Fix:** Make every deployment path require a successful scan and signed provenance for the exact image digest. Pass the digest from the trusted build, validate its source repository/ref and run identity, render `image@sha256:…`, and enforce signature and digest policy at admission. Remove release paths that cannot meet the same checks.

### H09 | High | Saved Terraform plans can expose reusable AKS credentials

**Evidence:** `.github/workflows/infra-deploy.yml:84-102`, `:167-177`, `infra/modules/aks/outputs.tf:28-31`, `infra/outputs.tf:35-38`, `infra/modules/aks/main.tf:32-59`. The workflow uploads the binary plan as a GitHub artifact. The Terraform configuration exports raw kubeconfig and does not declare Entra-integrated authorization or disable local accounts.

**Impact:** Binary plans can include prior state and sensitive values in cleartext even when the terminal masks them. Anyone with access to an affected artifact or state snapshot could gain reusable Kubernetes credentials, depending on what exists in state and the AKS credential mode.

**Fix:** Do not publish binary plans as ordinary repository artifacts. Apply an approved plan within a protected trust boundary or store it encrypted with restricted access, short retention, and integrity verification. Remove raw kubeconfig outputs, migrate AKS access to Entra and disable local accounts. Audit prior artifacts and state access and rotate any reusable credentials that may have been exposed.

## Medium

### M01 | Medium | Simulated checkout asserts payment completion without verification or idempotency

**Evidence:** `server/routes/payments.py:34-60`, `server/models/payment.py:16-23`, `client/src/components/CheckoutForm.svelte:59-64`, `README.md:3`. Checkout marks the payment completed and the cart checked out without a processor confirmation. There is no database constraint or atomic claim that guarantees one checkout transition per cart.

**Impact:** The workshop simulator produces completed-looking records without funds movement. If treated as real payment data, these records could wrongly trigger accounting or fulfillment. Concurrent submissions can also race the active-cart check and create duplicate records. No real charge or downstream fulfillment was identified.

**Fix:** Disable simulated checkout in production or expose it only in a clearly labeled demo environment with synthetic data. For real payments, use a hosted processor, verify signed confirmation and the expected order, amount, and currency, and atomically finalize the order with a unique idempotency key and database constraint.

### M02 | Medium | Payment lookup treats a transaction reference as authorization

**Evidence:** `server/routes/payments.py:63-80`, `server/models/payment.py:98-106`, `client/src/components/CheckoutForm.svelte:63-64`.

**Impact:** Anyone who learns a transaction UUID can read the amount, payment method, card last four, cart ID, status, and time. The UUID is random, so this is a disclosure-on-leak issue, not a predictable-ID enumeration finding.

**Fix:** Scope receipt queries to an authenticated purchaser or verified guest session. Return only fields necessary for the receipt, omit internal IDs and card last four unless justified, and serve payment responses with `Cache-Control: no-store`.

### M03 | Medium | The API proxy forwards across trust boundaries without an explicit policy

**Evidence:** `client/src/middleware.ts:9-34`. The route selector checks the full URL rather than the path. Requests copy all incoming headers, `fetch` follows redirects by default, and responses copy all upstream headers.

**Impact:** Non-API URLs containing API-looking query data can reach Flask. Caller-controlled host, forwarding, and other headers can cross a boundary that downstream code or infrastructure may assume is trusted. A future or compromised upstream redirect can move the request outside the configured host; no arbitrary upstream URL or present SSRF primitive was established.

**Fix:** Match only the normalized `/api/` pathname prefix and validate the configured upstream URL. Allowlist methods and necessary headers; strip hop-by-hop and forwarding headers and rebuild trusted metadata at the proxy. Reject redirects or handle only explicitly approved same-origin redirects, and filter upstream response headers.

### M04 | Medium | Public APIs permit avoidable memory, compute, and storage abuse

**Evidence:** `client/src/middleware.ts:18-28`, `server/app.py:13-22`, `server/routes/cart.py:19-22`, `:26-41`, `:60-69`, `server/routes/reviews.py:14-28`, `:32-70`, `server/models/base.py:8-21`.

**Impact:** The proxy buffers complete bodies and responses without an application-level deadline or size limit. Anonymous GET requests can persist carts, and anonymous review submissions can inflate storage and ratings under arbitrary display names. Review reads and writes load the entire history, amplifying each subsequent request.

**Fix:** Enforce byte and timeout limits at ingress, proxy, and Flask; validate JSON shape, field lengths, and numeric ranges. Create carts only on an allowed mutation, expire abandoned carts, and enforce quotas and rate limits. Bind reviews to verified users or a moderated guest identity, paginate them, and use indexed database aggregates rather than loading all rows.

### M05 | Medium | The production AKS control plane has no configured source restriction

**Evidence:** `infra/terraform.tfvars:9`, `:42`, `infra/variables.tf:121-125`, `infra/modules/aks/main.tf:46-54`.

**Impact:** A deployment using the checked-in settings exposes the Kubernetes API to Internet sources. Authentication still applies, but credentials or control-plane flaws would face no network restriction from these settings.

**Fix:** Prefer a private API endpoint reached by controlled runners and operators. Otherwise configure narrow trusted CIDRs and validate or reject an empty or unrestricted production allowlist at plan time.

### M06 | Medium | Terraform pins an AKS version outside standard support

**Evidence:** `infra/terraform.tfvars:25`, `infra/modules/aks/main.tf:9-11`.

**Impact:** AKS Kubernetes `1.28.5` is outside standard support as of this review. If a cluster is still running that version, the checked-in choice does not provide a supported security patch baseline. The deployed version was not inspected.

**Fix:** Set a currently supported AKS minor, use a supported security patch upgrade channel, and check allowed support windows in CI so old versions cannot remain pinned indefinitely.

### M07 | Medium | Containers run with default root privileges and unnecessary Kubernetes credentials

**Evidence:** `server/Dockerfile:1-11`, `:25`, `client/Dockerfile:1-12`, `k8s/server-deployment.yaml:20-25`, `k8s/client-deployment.yaml:20-25`, `k8s/namespace.yaml:5-8`. Neither image sets a non-root user; the manifests do not enforce non-root execution, restrict privilege escalation, drop capabilities, declare a seccomp profile, or opt out of service-account token mounting.

**Impact:** An application compromise can have more reach inside its container and may expose the default service-account token. No cluster-admin binding or container escape is asserted.

**Fix:** Run both images under explicit non-root UIDs. Set `runAsNonRoot`, `allowPrivilegeEscalation: false`, `seccompProfile: RuntimeDefault`, and drop `ALL` capabilities. Disable token automount for both workloads. Use a read-only root filesystem with a dedicated writable server data mount and enforce the Restricted Pod Security Standard.

### M08 | Medium | The backend has no workload-level ingress or egress isolation

**Evidence:** `infra/modules/aks/main.tf:37-44`, `infra/modules/networking/main.tf:22-32`, `k8s/server-deployment.yaml:56-69`, `k8s/client-deployment.yaml:25-27`. Network policy support is enabled, but the checked-in manifests define no workload policies. `ClusterIP` does not authenticate clients or isolate the service from other pods.

**Impact:** Other reachable workloads can call Flask directly and bypass any restrictions placed only at Astro. Compromise of either app has a broader lateral movement and egress surface.

**Fix:** Apply default-deny ingress and egress policies for the app namespace, then allow the frontend-to-backend port, DNS, and specific required maintenance/telemetry traffic. Authorize sensitive calls in Flask rather than relying on network location.

### M09 | Medium | Azure Storage backend setup favors broad access-key privileges

**Evidence:** `infra/backend.tf:10-16`, `docs/azure-setup-guide.md:176-200`, `scripts/validate-terraform-backend.sh:99-116`, `:151-159`. `use_oidc` is enabled, but the backend does not explicitly use Entra authentication for blob data, and the guide and validator recommend a management role that can list storage account keys.

**Impact:** A CI identity provisioned with that role can acquire broadly reusable keys for the storage account, defeating per-container data authorization. State disclosure or tampering can affect cloud credentials and subsequent deployments.

**Fix:** Set `use_azuread_auth = true` for the backend, disable Shared Key on the state account, and use narrowly scoped blob data permissions on the specific state container, plus only any metadata read permissions required by the chosen endpoint mode. Update the guide and validator to remove `listKeys`-capable roles.

### M10 | Medium | The security-review merge check can be skipped or accept incomplete output

**Evidence:** `.github/workflows/agent-review-orchestrator.yml:65-93`, `:135-138`, `:168-184`, `:225-229`, `.github/actions/run-review-agent/action.yml:115-132`.

**Impact:** The orchestrator can skip review for a missing token or fork; its path filter also misses client dependency locks and agent definitions. When a review runs, the launcher masks CLI failure, accepts a partial summary schema, and replaces a missing report with text without necessarily failing. A permissive branch ruleset could accept a skipped or incomplete review as clearance. Live rulesets were not inspected.

**Fix:** Require an always-reported, trusted security check on the reviewed commit, with secret-free checks or a mandatory maintainer review for fork/no-token cases. Cover dependency locks, CI, hooks, and agent configuration changes. Require successful execution, both complete output files, matching agent identity, nonnegative integer counts, and status/count consistency before consuming a result. Keep model review advisory to deterministic checks and human approval.

### M11 | Medium | Diagnostic output crosses into GitHub without data minimization

**Evidence:** `.github/workflows/sre-aks-postdeploy-health.yml:54-66`, `:97-104`, `.github/actions/run-review-agent/action.yml:115`, `:136-141`, `.github/workflows/agent-review-orchestrator.yml:179-201`, `:207-222`. The health job uploads unfiltered namespace logs and topology, and the review launcher archives raw agent output. The publisher copies model-supplied Markdown into write-enabled PR comments.

**Impact:** Runtime logs, tracebacks, request identifiers, and agent transcripts may expose deployment or customer data to repository/run readers. Unreviewed model text can also publish sensitive evidence or misleading content under a trusted automation identity. No runtime log contents were inspected.

**Fix:** Keep raw pod and agent logs in restricted diagnostics systems, not general repository artifacts. Export only allowlisted and redacted fields with short retention. Publish a typed, bounded summary with safely rendered fields; keep detailed security findings in restricted artifacts or security advisories with review before wider disclosure.

### M12 | Medium | Privileged build inputs are mutable or not integrity-locked

**Evidence:** `.github/workflows/server-deploy-aks.yml:29-44`, `.github/workflows/docker-build.yml:93-96`, `:207-210`, `server/requirements.txt:1-4`, `server/Dockerfile:1`, `:14-18`, `client/Dockerfile:1-7`, `infra/providers.tf:16-21`. Privileged workflows use action tags, the scanner is installed from an unversioned globally trusted apt source after cloud login, base images use mutable tags, pip requirements are floating, and Terraform has no checked-in provider lock. The client image uses `npm install` rather than enforcing the existing lock.

**Impact:** The inputs rebuilt or deployed need not be the reviewed versions. A compromised registry, action tag, or tooling distribution can execute in CI or persist in a released image. This is a supply-chain control finding, not a claim that a specific dependency version is vulnerable.

**Fix:** Pin actions to reviewed full SHAs, base images to maintained digests, and the scanner to a verified artifact and version; scan in a credential-free job. Lock Python dependencies with hashes, use `npm ci`, commit the Terraform provider lock, and enforce lockfiles in CI. Use minimal runtime stages without compilers or dev dependencies, and exclude local env files, credentials, and other unnecessary files from Docker build inputs.

### M13 | Medium | Developer MCP configuration runs mutable packages with access to local credentials

**Evidence:** `.copilot/mcp-config.json:3-10`, `.vscode/mcp.json:7-24`, `.vscode/settings.json:26-28`. The Copilot example can launch an unversioned npm MCP package with the developer's `GITHUB_TOKEN`; additional MCP packages specify `latest`. VS Code also preapproves terminal commands matching repo script paths.

**Impact:** If a developer enables these project configurations, a compromised package or an unreviewed change to a preapproved script can run as the developer and access local credentials or work. This does not imply unattended CI loads these developer settings.

**Fix:** Remove workspace-level terminal autoapproval. Pin vetted MCP packages and their integrity, require explicit enablement in trusted workspaces, and supply purpose-specific short-lived read-only credentials instead of a general developer token.

## Low

### L01 | Low | Any comment with the review marker can be selected as the update target

**Evidence:** `.github/workflows/agent-review-orchestrator.yml:214-222`.

**Impact:** A user-supplied comment can be mistaken for the bot's review comment, potentially causing the update to fail and preventing publication. The marker is not proof of authorship.

**Fix:** Require the exact leading marker and the expected immutable bot/app identity, or store and verify the comment ID created by the publisher.

### L02 | Low | Sensitive actions lack structured security audit events with a trusted request ID

**Evidence:** `client/src/middleware.ts:18-37`, `server/app.py:13-26`, `server/routes/cart.py:118-152`, `server/routes/payments.py:48-60`.

**Impact:** Standard request logs do not provide a reliable way to correlate authorization failures, cart changes, checkout transitions, or abuse across the proxy and API. Raw request logs are not a substitute for a redacted audit trail.

**Fix:** Generate a trusted request ID at ingress and propagate it to Flask. Emit structured allowlisted audit events for security-relevant decisions and transactions, with redaction, restricted retention, and alerting. Never record session IDs, card fragments, or raw bodies.

### L03 | Low | Optional Java upgrade hooks store raw tool input in the worktree

**Evidence:** `.github/java-upgrade/hooks/scripts/recordToolUse.sh:19-27`, `.github/java-upgrade/hooks/scripts/recordToolUse.ps1:10-17`.

**Impact:** If these optional hooks are used, terminal arguments can include sensitive data and are stored as raw records in the repository directory, where they can be shared or accidentally committed. An input field is also used directly as the filename without validation.

**Fix:** Parse hook JSON with a real parser, validate the session ID before path construction, and store only allowlisted, redacted metadata in a private directory outside the worktree with restrictive permissions and bounded retention.

### L04 | Low | The browser-facing app lacks an explicit framing and content security policy

**Evidence:** `client/astro.config.mjs:9-21`, `client/src/layouts/Layout.astro:12-24`, `k8s/client-deployment.yaml:59-71`.

**Impact:** The checked-in deployment does not restrict third-party framing of the cart/checkout UI and lacks a CSP to limit the effects of a future script injection. No current client XSS was identified in the reviewed templates.

**Fix:** Set CSP at the gateway or Astro response layer, including `frame-ancestors 'none'` (or a narrow intended allowlist), `object-src 'none'`, and compatible script policies. Add `X-Content-Type-Options: nosniff` and a restrictive `Referrer-Policy`. Test Astro and Svelte hydration before enforcing a nonce/hash-based script policy.

### L05 | Low | Several Actions jobs retain permissions and checkout credentials they do not use

**Evidence:** `.github/workflows/client-deploy-aks.yml:23-29`, `.github/workflows/server-deploy-aks.yml:23-29`, `.github/workflows/infra-deploy.yml:6-29`, `:105-107`, `.github/workflows/weekly-research.lock.yml:21-28`, `.github/workflows/update-docs.lock.yml:22-29`.

**Impact:** GHCR-only build jobs can request OIDC tokens unnecessarily. The infrastructure workflow gives all jobs PR write access for a step that cannot run on its current triggers. Legacy model jobs grant `read-all` and persist checkout credentials without a demonstrated need. Each widens the authority available to a compromised action or dependency.

**Fix:** Default to `permissions: {}` and grant only necessary permissions per job. Remove unused OIDC and PR writes, enumerate concrete read scopes for model jobs, and set `persist-credentials: false` wherever the job does not need authenticated Git writes.

## Controls observed and verification boundaries

- Catalog search and sorting use SQLAlchemy expressions and a sort allowlist; no raw SQL injection was identified in the reviewed routes. Review text is rendered through normal escaped Svelte interpolation. Flask does not register broad CORS in the app; same-origin proxying is not authentication.
- The debug blueprint is guarded in code, the server service is `ClusterIP`, deployment manifests have resource limits, and Terraform disables ACR admin access and its public network path. Those controls do not remedy the specific exposures above.
- Most standard workflow scripts use event context or environment variables rather than interpolating raw issue/PR bodies into code. Newer agentic lock workflows show scoped permissions, role checks where applicable, and separated safe-output jobs; the legacy workflows and custom launcher need the specific fixes above.
- Source credential-pattern screening did not establish a committed live credential. Binary database contents, repository history, GitHub secret configuration and rulesets, deployed network overlays, and current image/advisory status were not verified. Keep security report publication restricted until critical and high findings are addressed.
