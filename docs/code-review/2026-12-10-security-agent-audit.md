# Security review: Tailspin Toys

**Ready for production: No.** **Critical: 0 | High: 10 | Medium: 14 | Low: 4.** The production manifests enable an unauthenticated memory-exhaustion endpoint, expose the Flask debugger through the API proxy, and serve traffic over plaintext HTTP. Cart mutations lack ownership checks, and the review pipeline executes code from the commit it reviews in a job that receives a secret.

## Scope and method

Read-only static review of the repository, emphasizing `server/`, `client/src/`, `k8s/`, `infra/`, both Dockerfiles, and active GitHub Actions workflows and their supporting actions, agent definitions, scripts, and documentation. Targeted checks: (1) OWASP access control and payment integrity; (2) request validation, injection, and abuse resistance; (3) Zero Trust transport, workload identity, and network boundaries; (4) CI credentials, permissions, and software supply chain; (5) LLM instruction provenance, tool privileges, and output handling.

Severity reflects the checked-in configuration and known preconditions. No live deployment, repository rulesets, cloud roles, artifact contents, Git history, binary fixture contents, or current dependency advisory results were verified. No workloads, workflows, or vulnerability probes were run.

## High

### H01 — Production exposes an unauthenticated memory-exhaustion endpoint
**Locations:** `k8s/server-deployment.yaml:12`, `k8s/server-deployment.yaml:28`, `server/app.py:25`, `server/routes/debug.py:17`, `server/routes/debug.py:42`, `client/src/middleware.ts:27`.

**Impact:** The application-level debug flag exists but is explicitly enabled in the production manifest. The public proxy forwards requests to the route, which retains allocations without a per-request or cumulative cap. A caller can exhaust the only declared backend replica or repeatedly disrupt service. A ClusterIP and a container memory limit do not prevent this.

**Fix:** Disable the flag in production and exclude debug routes from the public proxy. Keep the tool in a private, authenticated diagnostic environment with bounded allocations, rate limits, and no state-changing GET.

### H02 — The production image starts Flask with the interactive debugger enabled
**Locations:** `server/Dockerfile:25`, `server/app.py:29`, `client/src/middleware.ts:20`, `client/src/middleware.ts:34`.

**Impact:** The image invokes the Flask development server with `debug=True`, independently of `ENABLE_DEBUG_ENDPOINTS`. Unhandled API exceptions can expose debug tracebacks to clients. The interactive debugger can evaluate Python if its host and PIN checks are satisfied; this review did not establish that those checks can be bypassed.

**Fix:** Use a supported production WSGI server, disable the Werkzeug debugger and reloader in production, and return generic error responses with details only in restricted logs. Verify the production image does not serve debugger pages.

### H03 — Cart item updates and deletes have no ownership check
**Locations:** `server/routes/cart.py:97`, `server/routes/cart.py:118`, `server/routes/cart.py:144`, `server/models/cart.py:63`.

**Impact:** PUT and DELETE resolve an integer item ID without verifying the caller's identity, cart ownership, or whether the cart is still active. They return the parent cart, including its session identifier. This permits unauthorized cart reads and changes and lets callers alter checked-out cart contents.

**Fix:** Bind carts to a verified account or a server-issued, protected guest session. Scope both mutations to an item in that principal's active cart; return a uniform not-found response for inaccessible items. Never serialize the session credential. Add cross-session and checked-out-cart authorization tests.

### H04 — Checkout records a completed payment without settlement
**Locations:** `server/routes/payments.py:23`, `server/routes/payments.py:48`, `server/routes/payments.py:57`, `server/models/payment.py:17`, `client/src/components/CheckoutForm.svelte:62`.

**Impact:** Checkout accepts a payment method and optional last four digits, then stores `completed` and checks out the cart without provider authorization or capture. The UI labels completion as a successful payment. If deployed for real crowdfunding, the resulting records are not proof that funds were collected. The active-cart check and write are also not guarded by a unique payment-per-cart constraint or an atomic transition.

**Fix:** Keep simulated checkout disabled or clearly marked in production. For real checkout, create a pending payment using a provider-hosted/tokenized flow; verify signed provider confirmation against order, amount, and currency before atomically marking it paid. Use provider idempotency and database constraints to prevent duplicate transitions.

### H05 — The declared public storefront and API are served over HTTP
**Locations:** `k8s/client-deployment.yaml:64`, `k8s/client-deployment.yaml:68`, `.github/workflows/app-deploy.yml:191`.

**Impact:** The public Service exposes port 80 directly to the Astro server, with no TLS ingress or gateway in the repository. On that path, network intermediaries can read or change session identifiers, checkout traffic, responses, and storefront JavaScript.

**Fix:** Terminate TLS at a managed ingress or gateway, make the client Service internal, remove the public plaintext path, and redirect HTTP at the edge. Enable HSTS after verifying HTTPS and require `Secure` session cookies.

### H06 — The secret-bearing review job executes PR-controlled review code
**Locations:** `.github/workflows/agent-review-orchestrator.yml:72`, `.github/workflows/agent-review-orchestrator.yml:92`, `.github/workflows/agent-security-review.yml:77`, `.github/workflows/agent-security-review.yml:94`, `.github/workflows/agent-security-review.yml:102`, `.github/workflows/agent-architecture-review.yml:76`, `.github/workflows/agent-architecture-review.yml:92`, `.github/actions/run-review-agent/action.yml:97`, `.github/actions/run-review-agent/action.yml:105`.

**Impact:** Eligible same-repository PRs supply the revision from which the job loads the local composite action and agent definition. The action receives `COPILOT_GITHUB_TOKEN`. Code from the branch can therefore run before CLI tool rules apply, access the supplied token, or falsify review evidence. Skipping fork PRs and not persisting checkout credentials reduce exposure but do not protect this boundary.

**Fix:** Load the workflow, composite action, agent definition, and hooks only from a protected, pinned revision. Fetch the candidate separately as read-only data. Use enforceable filesystem and egress isolation, disable candidate hooks and tool configuration, and broker model access so reviewed code never inherits a reusable credential.

### H07 — The autonomous test-improver agent has direct repository write access
**Locations:** `.github/workflows/daily-test-improver.lock.yml:23`, `.github/workflows/daily-test-improver.lock.yml:303`, `.github/workflows/daily-test-improver.lock.yml:387`, `.github/workflows/daily-test-improver.lock.yml:390`, `.github/workflows/daily-test-improver.md:12`.

**Impact:** The agent reads repository and issue content while holding a token with Actions, contents, issues, and PR write privileges. Its tools can push commits and create or delete files directly. Indirect prompt injection can therefore affect branches, PRs, or issue state within token and ruleset limits, without a separate trusted publishing decision.

**Fix:** Give the model only read permissions and a scratch workspace. Have a separate, narrowly scoped job validate proposed paths, patch size, and target branch, then open a draft PR for human approval. Remove direct write tools, restrict network access, and enforce branch and workflow-file protections outside the model.

### H08 — AKS can deploy images that did not pass the image scan
**Locations:** `.github/workflows/docker-build.yml:100`, `.github/workflows/docker-build.yml:214`, `.github/workflows/server-deploy-aks.yml:43`, `.github/workflows/client-deploy-aks.yml:43`, `.github/workflows/app-deploy.yml:96`, `k8s/server-deployment.yaml:23`, `k8s/client-deployment.yaml:23`.

**Impact:** ACR builds have Trivy gates, but the component workflows build, push, and deploy separate GHCR images without those gates. The generic deploy workflow only substitutes an `ACR_LOGIN_SERVER` placeholder that the current manifests do not contain, leaving mutable GHCR `latest` references. A successful ACR scan therefore does not establish what code runs on AKS.

**Fix:** Build once and scan the exact digest before publishing or deploying. Sign and attest that digest with the source commit and scan result; make all deployment paths verify it and render `image@sha256:...`. Reject unsigned, unscanned, and tag-only images at admission.

### H09 — Cloud OIDC access is shared across jobs with different trust needs
**Locations:** `.github/workflows/infra-deploy.yml:26`, `.github/workflows/infra-deploy.yml:48`, `.github/workflows/infra-deploy.yml:145`, `.github/workflows/infra-deploy.yml:235`, `.github/workflows/docker-build.yml:48`, `.github/workflows/server-deploy-aks.yml:26`, `.github/workflows/server-deploy-aks.yml:97`, `.github/workflows/sre-aks-postdeploy-health.yml:28`, `docs/azure-setup-guide.md:65`, `docs/azure-setup-guide.md:115`.

**Impact:** Plan, apply, destroy, image builds, deployment, and health checks reference the same Azure client ID. Apply and destroy are not bound to a protected GitHub environment, and some build jobs request OIDC without using Azure. The setup guide recommends subscription-wide Contributor and optionally a PR federation subject. If provisioned that way, compromise of an eligible lower-trust job can grant cloud write access far beyond its task. Live federation and role assignments were not available.

**Fix:** Separate read-only planning, image publishing, namespace deployment, and infrastructure apply identities. Bind each federated subject to a protected environment or trusted ref, scope Azure and Kubernetes roles to the target resources, and remove PR federation for privileged identities. Require protected-environment approval for production apply/destroy; remove unused OIDC and repository write permissions.

### H10 — Terraform uploads saved plans that can contain AKS credentials
**Locations:** `.github/workflows/infra-deploy.yml:86`, `.github/workflows/infra-deploy.yml:96`, `infra/modules/aks/outputs.tf:28`, `infra/outputs.tf:35`.

**Impact:** Terraform saved plans can contain sensitive values and prior state in cleartext even when the terminal masks them. The configuration retains raw kubeconfig data, and the workflow publishes the plan as a GitHub artifact. A plan against an existing deployment can expose cluster credentials to artifact readers who are not cluster operators; the contents of any actual artifact were not inspected.

**Fix:** Remove raw kubeconfig outputs and move to Entra-backed authentication without reusable local credentials. Keep binary plans in protected, encrypted storage scoped to the approved apply job, and publish only a redacted change summary. Review existing artifacts and state for exposed credentials and revoke or rotate them where necessary.

## Medium

### M01 — Payment lookup treats a transaction ID as authorization
**Locations:** `server/routes/payments.py:63`, `server/routes/payments.py:73`, `server/models/payment.py:22`, `server/models/payment.py:98`.

**Impact:** The random UUID is difficult to guess, but anyone who obtains it can fetch the payment amount, method, last four digits, and associated IDs without an ownership check. The reference is in the URL, where access logs can retain it.

**Fix:** Authorize payment reads against the owning account or verified guest session. Return only fields the receipt needs, omit card suffix by default, and use `Cache-Control: no-store` for sensitive responses.

### M02 — Guest cart credentials appear in URLs and deployment artifacts
**Locations:** `client/src/components/CartPage.svelte:26`, `client/src/components/CartPage.svelte:43`, `client/src/components/CartButton.svelte:21`, `server/routes/cart.py:36`, `server/routes/payments.py:34`, `.github/workflows/sre-aks-postdeploy-health.yml:62`, `.github/workflows/sre-aks-postdeploy-health.yml:97`.

**Impact:** The browser keeps the guest cart credential in `localStorage` and sends it in request URLs. The backend accepts it as the cart selector for reads and checkout. URLs can be recorded in access logs, and the post-deploy workflow uploads raw pod logs to an artifact, widening access to any credentials those logs contain.

**Fix:** Issue a high-entropy, expiring server-side guest session via an `HttpOnly`, `Secure`, appropriately `SameSite` cookie. Bind cart and checkout access to it, enforce CSRF protection for cookie-authenticated writes, and remove credentials from URLs, responses, and logs. Use redacted health evidence instead of uploading raw logs.

### M03 — The proxy forwards requests and headers across an overly broad boundary
**Locations:** `client/src/middleware.ts:10`, `client/src/middleware.ts:14`, `client/src/middleware.ts:20`, `client/src/middleware.ts:27`, `client/src/middleware.ts:34`.

**Impact:** The middleware checks the full URL for `/api/`, so a match outside the path can forward a non-API request to Flask. It forwards client-controlled headers without allowlisting and follows upstream redirects by default. This gives unintended requests and headers access to the internal service. The configured upstream origin itself is not taken from user input.

**Fix:** Classify requests using the parsed pathname and an explicit route/method allowlist. Keep the upstream origin fixed, do not follow arbitrary redirects, and forward only necessary request and response headers. Strip client-supplied proxy metadata and reconstruct trusted metadata at the edge.

### M04 — Public input and expensive operations are not bounded
**Locations:** `client/src/middleware.ts:21`, `client/src/middleware.ts:27`, `server/routes/cart.py:19`, `server/routes/cart.py:68`, `server/routes/games.py:60`, `server/routes/reviews.py:18`, `server/routes/reviews.py:39`, `server/routes/reviews.py:64`.

**Impact:** The proxy buffers request and response bodies without a size cap or an application timeout. The API permits unauthenticated GETs to create cart rows, accepts cart quantities without a maximum, and reads entire result sets. Some handlers dereference unvalidated JSON fields, causing server errors. Even with debug routes disabled, large or repeated requests can drive memory, database growth, and response costs.

**Fix:** Enforce byte caps and deadlines before buffering at the edge and in Flask. Validate JSON object types and field bounds, cap quantities, paginate list responses, and compute aggregates in the database. Make cart GET read-only; rate-limit writes and expire abandoned sessions.

### M05 — Anonymous reviews can impersonate users and manipulate ratings
**Locations:** `server/routes/reviews.py:32`, `server/routes/reviews.py:45`, `server/routes/reviews.py:61`, `server/routes/reviews.py:70`, `client/src/components/ReviewSection.svelte:219`.

**Impact:** A caller can choose any display name and repeatedly submit ratings that update public game scores. Rendering as escaped text prevents HTML injection in this display path but does not establish identity or stop rating abuse.

**Fix:** Derive authorship from verified identity and enforce one review per eligible account and game at the database level. Rate-limit and moderate submissions. If anonymous reviews are intentional, identify them as unverified and apply an abuse-control policy before including their scores.

### M06 — Workloads run without a restricted container security context
**Locations:** `server/Dockerfile:1`, `server/Dockerfile:25`, `client/Dockerfile:1`, `client/Dockerfile:12`, `k8s/server-deployment.yaml:20`, `k8s/client-deployment.yaml:20`, `k8s/namespace.yaml:5`.

**Impact:** The images and manifests do not require a non-root user, drop Linux capabilities, disable privilege escalation, or enforce seccomp. The workloads do not opt out of default ServiceAccount token mounts. A process compromise would therefore have more local privileges, writable surface, and credentials than the application needs.

**Fix:** Run both images as dedicated unprivileged users. Set `runAsNonRoot`, `allowPrivilegeEscalation: false`, `seccompProfile: RuntimeDefault`, `capabilities.drop: ["ALL"]`, and `automountServiceAccountToken: false`. Use a read-only root filesystem with a minimal writable data path for SQLite and enforce restricted Pod Security on the namespace.

### M07 — Network policy is supported but traffic is not isolated
**Locations:** `infra/modules/aks/main.tf:38`, `k8s/server-deployment.yaml:62`, `k8s/client-deployment.yaml:26`.

**Impact:** AKS enables network-policy support, but the supplied manifests do not restrict pod ingress or egress. `ClusterIP` does not prevent other in-cluster workloads from calling Flask or bypassing controls added to the Astro proxy.

**Fix:** Apply default-deny ingress and egress policies, then allow the selected frontend to reach the backend and permit only necessary DNS, ingress, and telemetry flows. Validate both denied and allowed paths, including health probes.

### M08 — Terraform leaves the AKS control plane broadly reachable and local accounts enabled
**Locations:** `infra/terraform.tfvars:42`, `infra/variables.tf:121`, `infra/modules/aks/main.tf:4`, `infra/modules/aks/main.tf:52`, `infra/modules/aks/outputs.tf:28`.

**Impact:** The production variable sets an empty authorized IP range on a non-private cluster. The configuration does not disable local accounts or declare managed Entra integration. API authentication is still required, but any reachable client can target the control plane, and a leaked static kubeconfig is more useful.

**Fix:** Use a private control plane reachable from approved runners and operator networks, or require a nonempty narrow CIDR allowlist in production. Enable managed Entra integration with scoped RBAC, disable local accounts, and rotate legacy credentials.

### M09 — The configured AKS release is outside upstream security maintenance
**Locations:** `infra/terraform.tfvars:25`, `infra/variables.tf:75`, `infra/modules/aks/main.tf:9`.

**Impact:** The desired Kubernetes version is pinned to `1.28.5`, an old patch in a release series outside upstream security support. An installation still running it misses subsequent upstream fixes; a provider may also refuse the version. The running cluster version and support tier were not verified.

**Fix:** Move to an Azure-supported release for the deployment region and configure a supported patch upgrade channel for control plane and nodes. Gate changes against the supported-version list and monitor patch compliance.

### M10 — Terraform state authentication permits storage-account key retrieval
**Locations:** `infra/backend.tf:10`, `infra/backend.tf:15`, `docs/azure-setup-guide.md:181`, `docs/azure-setup-guide.md:200`.

**Impact:** The backend enables OIDC without explicitly selecting Entra data-plane authentication. The guide recommends a role with `listKeys`. Using an account key bypasses per-container data-plane scoping and gives a compromised identity broader access to state than necessary.

**Fix:** Set `use_azuread_auth = true` for the state backend, grant the state identity container-scoped blob access and only necessary metadata roles, and remove `listKeys`. Disable shared-key access after migration and keep state on a restricted storage network.

### M11 — The security review gate can accept incomplete or skipped reviews
**Locations:** `.github/actions/run-review-agent/action.yml:164`, `.github/actions/run-review-agent/action.yml:178`, `.github/actions/run-review-agent/action.yml:184`, `.github/workflows/agent-review-orchestrator.yml:87`, `.github/workflows/agent-review-orchestrator.yml:107`, `.github/workflows/agent-review-orchestrator.yml:191`, `.github/workflows/agent-review-orchestrator.yml:248`, `.github/workflows/agent-review-orchestrator.yml:283`.

**Impact:** The action can accept a passing summary even if the CLI exits with an error or no real report is produced. Validation does not enforce the full schema or status/count consistency. The publish job is skipped when agents are not dispatched, including missing secrets and excluded dependency or agent configuration paths. GitHub treats skipped jobs as successful for required checks, so this workflow alone does not guarantee a complete review.

**Fix:** Use a trusted, always-evaluated required gate. Require an exit code of zero, a non-placeholder report, matching agent and reviewed SHA, and a strict schema with nonnegative integer counts and policy-consistent status. Cover dependency and agent configuration changes; send security-relevant changes that cannot run the agent to a required human-review path.

### M12 — Agent-generated content is published without an independent content check
**Locations:** `.github/actions/run-review-agent/action.yml:164`, `.github/actions/run-review-agent/action.yml:258`, `.github/workflows/agent-review-orchestrator.yml:365`, `.github/workflows/agent-review-orchestrator.yml:386`, `.github/workflows/agent-review-orchestrator.yml:399`, `.github/workflows/agent-review-orchestrator.yml:528`.

**Impact:** Raw logs are archived, and model-controlled report text is copied into PR comments and audit branches; truncation is not sanitization. Prompt-influenced output can disclose internal material or present misleading links, mentions, and review instructions under the bot identity. GitHub sanitizes rendered HTML, but that does not verify the content is safe to publish.

**Fix:** Render public comments from a strict finding schema, escape Markdown controls, and restrict links and mentions. Scan and redact reports and logs before upload, restrict access to raw evidence, and require human approval before publishing sensitive or free-form content.

### M13 — Privileged workflows consume mutable action references and retain checkout credentials
**Locations:** `.github/workflows/server-deploy-aks.yml:29`, `.github/workflows/server-deploy-aks.yml:44`, `.github/workflows/server-deploy-aks.yml:97`, `.github/workflows/infra-deploy.yml:44`, `.github/workflows/infra-deploy.yml:48`, `.github/workflows/daily-test-improver.lock.yml:303`, `.github/workflows/weekly-research.lock.yml:23`, `.github/workflows/update-docs.lock.yml:24`, `.github/dependabot.yml:10`.

**Impact:** Many jobs run actions by tag with package write access, cloud OIDC, or model credentials. A changed tag can run different code at the same reference. Several checkouts retain credentials unnecessarily, and some agent jobs grant `read-all` instead of scoping their inputs.

**Fix:** Pin external actions to reviewed full commit SHAs, enforce a permitted-action policy, and enable monitored updates for Actions. Set `persist-credentials: false` except where explicitly needed for an authorized push, and give each job only its required scopes. Move any event, input, or artifact-derived values used by shell scripts into environment variables and validate them as data rather than interpolating them into script source.

### M14 — Production container builds do not lock all dependencies and base images
**Locations:** `server/requirements.txt:1`, `server/Dockerfile:1`, `server/Dockerfile:9`, `server/Dockerfile:15`, `client/Dockerfile:1`, `client/Dockerfile:6`, `.github/dependabot.yml:10`.

**Impact:** The Python build resolves unpinned dependencies, the Node image uses `npm install` rather than enforcing the committed lockfile with `npm ci`, and base image tags can move. Rebuilding the same commit can thus change installed software. Compilers and build dependencies left in runtime images also expand the attack surface.

**Fix:** Maintain a hash-locked Python dependency set, use `npm ci`, and pin base images to maintained digests. Separate build and runtime stages and copy only runtime artifacts and dependencies. Generate SBOMs and automate dependency updates and vulnerability checks across Python, Node, and base images.

## Low

### L01 — The storefront does not configure browser security headers
**Locations:** `client/astro.config.mjs:9`, `client/src/middleware.ts:10`, `client/src/layouts/Layout.astro:14`, `k8s/client-deployment.yaml:64`.

**Impact:** The checked-in HTTP path does not visibly enforce CSP or frame restrictions. This removes a mitigation for future script injection and allows storefront pages to be framed where the browser would otherwise restrict them.

**Fix:** Set a tested CSP with `frame-ancestors`, `object-src`, and `base-uri` restrictions and a compatible script policy. Add `X-Content-Type-Options: nosniff` and a restrictive `Referrer-Policy`, ideally at the TLS edge.

### L02 — The session-start secret detector gives false assurance
**Locations:** `.github/hooks/sensitive-data-detector.sh:47`, `.github/hooks/sensitive-data-detector.sh:83`, `.github/hooks/sensitive-data-detector.sh:90`, `.github/hooks/sensitive-data-detector.sh:106`.

**Impact:** The detector samples only the first environment entry for each name prefix and then applies patterns that do not recognize many opaque token values. A credential can be present while the audit message says no sensitive information was found. This is a weak advisory control, not an enforced secret boundary.

**Fix:** Inspect variable names and presence separately from content detection, fail closed on scanner errors, and log only redacted findings. Add tests with synthetic credential shapes and enforce secret exclusion in the runner independently of hooks.

### L03 — The client image can copy local credentials into image layers
**Locations:** `client/Dockerfile:4`, `client/.dockerignore:1`, `.gitignore:19`, `.github/workflows/client-deploy-aks.yml:54`.

**Impact:** The Docker build copies the entire client context, and its Docker ignore file does not exclude environment files or local npm credentials. Git ignore rules do not apply to Docker. A build from a populated developer workspace can embed ignored files in layers, including any image later made public. No such file was identified in the checkout.

**Fix:** Copy an allowlisted set of build inputs and only required runtime files into the final image. Exclude local environment and credential files from build contexts and pass authorized build credentials through ephemeral secret mounts.

### L04 — The load test defaults to a public destination
**Locations:** `loadtest/k6/tailspin-stress.test.js:6`, `loadtest/k6/tailspin-stress.test.js:21`, `loadtest/k6/tailspin-stress.test.js:57`.

**Impact:** Running the stress test without a target override sends traffic to a hard-coded public address. An accidental invocation can affect shared or production service availability.

**Fix:** Require an explicit target, restrict ordinary runs to approved nonproduction hosts, and require a separately authorized production run with bounded traffic and an abort threshold.

## Controls observed

The reviewed Flask queries use SQLAlchemy expressions with an allowlisted sort mapping; no unsafe raw SQL or application-wide permissive CORS was identified. The reviewed game and review display paths render text with escaping. Terraform configures ACR without an admin account or public access and scopes the kubelet to `AcrPull`. The newer generated agentic workflows separate agent execution from privileged safe-output jobs; apply that pattern to the legacy agent jobs and strengthen the boundary in H06.

---
_Generated by the `agent: security` agent (model `GPT-5.4`) on commit `8bb7341a139ead24db3d16e4f941bce7b925bfab` in [run 48542313540](https://github.com/sombaner/tailspin-toystore/actions/runs/48542313540). Owner: @sombaner._
