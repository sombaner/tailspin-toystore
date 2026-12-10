# Tailspin Toys security review

**Ready for production: No.** **Status: warn.** **0 critical, 12 high, 13 medium, 4 low.** Disable the production debug surfaces first, then enforce cart ownership and verified payment state, isolate PR reviews from credentials, and require scanned image digests for every deployment.

## Scope and review plan

This was a read-only static review of the repository snapshot, with emphasis on `server/`, `client/src/`, `k8s/`, `infra/`, both Dockerfiles, and active GitHub Actions and agent workflow definitions. Supporting scripts, dependency manifests, agent/MCP configuration, tests, and deployment documentation were inspected where they define or verify security controls. The app is described as a workshop demo; findings distinguish that intent from what the production manifests and public endpoints actually allow.

1. **Access control and transaction integrity (OWASP A01/A04):** Trace identity, cart ownership, payment state transitions, and review abuse.
2. **Injection and trust boundaries (OWASP A03/A05/A10):** Follow untrusted data through the browser proxy, Flask, SQLAlchemy, and Actions scripts. Check debug exposure and resource limits.
3. **Zero Trust and data protection (OWASP A02/A05/A09):** Check transport, workload identity and network policy, Terraform state, payment data, and log handling.
4. **Build and release integrity (OWASP A06/A08):** Trace image scanning, provenance, dependency resolution, and privilege on every Azure and GHCR deployment path.
5. **Agent security (OWASP LLM01/02/05/06):** Separate untrusted PR, issue, and log content from agent instructions and credentials; validate agent output before gating or publishing. No in-app LLM or ML runtime was found.

The checked-in configuration establishes the paths below; live endpoints, Azure roles, GitHub settings and secret scopes, repository history, and vulnerability databases were not verified. No exploit reproduction or live testing was performed. The reviewed API queries use SQLAlchemy expressions and an allowlisted sort mapping (`server/routes/games.py:9`, `:49–56`); no raw-SQL injection was found in those paths. Review text is rendered with normal Svelte interpolation (`client/src/components/ReviewSection.svelte:219–223`), not raw HTML. No permissive Flask CORS configuration was found; same-origin proxying is not authentication.

## High — fix before production

### H01 — The production deployment exposes an unauthenticated memory-exhaustion endpoint

**Evidence:** `k8s/server-deployment.yaml:12`, `:28–29`, `:48–54`; `server/app.py:24–26`; `server/routes/debug.py:17`, `:30–45`; `client/src/middleware.ts:10–27`; `client/src/pages/index.astro:20`.

**Impact:** The Flask blueprint is off by default but explicitly enabled on the single deployed backend replica and reachable through the public client proxy. An unauthenticated caller can cause unbounded retained allocations, including through a state-changing GET, and exhaust the pod memory limit. The deployment can lose all backend service until recovery, and the request can be repeated.

**Fix:** Remove `ENABLE_DEBUG_ENDPOINTS` from production and block the debug path at the public boundary; hide the tool in production builds. If the demonstration is needed, run it on a separate, access-controlled non-production instance with POST-only mutations, an allocation ceiling per request and per process, an automatic reset, and a rate limit.

### H02 — The production container starts Flask with the interactive debugger enabled

**Evidence:** `server/Dockerfile:25`; `server/app.py:28–29`; `client/src/middleware.ts:27–35`.

**Impact:** This is separate from `ENABLE_DEBUG_ENDPOINTS`. Unhandled API exceptions can expose Werkzeug tracebacks and internal source details through the proxy. The interactive debugger can execute Python if its host and PIN checks are satisfied; this review did not establish a PIN bypass or unauthenticated code execution.

**Fix:** Run a production WSGI server with the debugger and reloader disabled. Bind local debug explicitly to loopback in a separate development command. Return a generic JSON error for unhandled API failures and keep redacted diagnostics in restricted logs.

### H03 — Cart item updates and deletes do not verify ownership

**Evidence:** `server/routes/cart.py:97–131`, `:134–152`; `server/models/cart.py:61–67`; `server/routes/payments.py:23–36`; `client/src/components/CartPage.svelte:25–43`, `:60–81`.

**Impact:** Mutation routes locate items by integer ID alone, without checking the caller's session or whether the cart is still active. They return the full parent cart, including the session identifier that the API accepts for cart lookup and checkout. This enables cross-cart reading, modification and forced checkout, as well as changes to checked-out cart items.

**Fix:** Issue a server-generated session identifier in a `Secure`, `HttpOnly`, `SameSite` cookie, add CSRF protection for cookie-authenticated mutations, and scope each read or mutation to the verified owner. Enforce the active state on mutations and stop putting bearer session identifiers in URLs, response bodies or logs. Add cross-session authorization tests for each cart operation.

### H04 — Checkout records a completed payment without provider verification

**Evidence:** `server/routes/payments.py:19–25`, `:34–60`; `server/models/payment.py:13–24`; `client/src/components/CheckoutForm.svelte:37–54`.

**Impact:** A payment-method choice and optional last four digits are not proof of settlement. The backend writes `completed` and `checked_out` without contacting a provider. If a campaign, fulfillment, or accounting process trusts that state, it can treat an unpaid order as paid. The read-then-write transition also lacks an idempotency key or database uniqueness constraint for a completed checkout per cart; concurrent requests are not safely deduplicated.

**Fix:** Disable or explicitly isolate simulated checkout from production. For real payments, create pending provider sessions, use provider-hosted collection, and transition only on a verified provider result matched to the expected cart, amount, and currency. Deduplicate provider events and enforce the state transition and checkout uniqueness transactionally.

### H05 — The Astro proxy trusts browser-supplied routing headers and follows redirects

**Evidence:** `client/src/middleware.ts:4`, `:9–27`, `:28–35`; `k8s/client-deployment.yaml:25–27`.

**Impact:** The route guard searches the entire URL rather than enforcing an API pathname prefix. The proxy forwards every header, including `Host`, forwarding headers, and credentials, and fetch follows upstream redirects by default. Flask/Werkzeug can produce absolute routing redirects based on the received host. If attacker-controlled host information reaches that path, an outbound request can leave the intended Flask origin; the initial upstream origin itself is configured, not directly selected by the caller. Wholesale response-header forwarding also lets backend responses set browser-origin cookies or policies unintentionally.

**Fix:** Match the parsed pathname against the intended API prefix or route allowlist. Parse and validate a fixed upstream origin; build fresh request headers with only the data required by the API, derive any trusted forwarding metadata at the edge, and do not forward inbound host or hop-by-hop headers. Reject redirects or handle them explicitly with a same-origin check. Allowlist response headers and cookie behavior, and restrict pod egress.

### H06 — The public deployment serves checkout traffic over plain HTTP

**Evidence:** `k8s/client-deployment.yaml:59–71`, `:25–27`; `.github/workflows/app-deploy.yml:179–191`, `:296`; `DEPLOYMENT_INSTRUCTIONS.md:66`.

**Impact:** The checked-in public entry point exposes port 80 directly to the client container and documents HTTP as the application URL. Without an independently enforced TLS edge, on-path parties can read or change cart identifiers, checkout requests, receipts, and the application's JavaScript. The proxy-to-Flask hop is also cleartext.

**Fix:** Terminate TLS at a managed ingress or gateway with HTTPS redirection and HSTS, and make the application Service private behind it rather than exposing a parallel HTTP path. Restrict the backend to that proxy and encrypt the service hop where it crosses a trust boundary. Update smoke probes and deployment documentation to use the canonical HTTPS name.

### H07 — Credentialed review jobs execute action code from the revision being reviewed

**Evidence:** `.github/workflows/agent-review-orchestrator.yml:13–15`, `:56–72`, `:106–132`; `.github/workflows/agent-security-review.yml:56–83`; `.github/workflows/agent-architecture-review.yml:55–79`; `.github/actions/run-review-agent/action.yml:62–95`.

**Impact:** For eligible same-repository PRs, the jobs check out the PR head and then invoke a local composite action and agent configuration from that checkout. A contributor able to push a same-repository review branch can change what runs before the review completes, including the code that receives the Copilot credential and produces the gate inputs. Forks are skipped and checkout credentials are not persisted, but neither protects the separately supplied secret. CLI tool and URL permissions are not an OS boundary around the composite action or workspace hooks.

**Fix:** Load the workflow, runner action, prompt, agent profile, and hooks from a protected revision or a SHA-pinned trusted repository. Mount the reviewed source as read-only data in a separate sandbox, disable repository hooks and custom MCP loading, and enforce egress and filesystem restrictions outside the CLI. Broker a short-lived, single-purpose model credential so untrusted processes never inherit it. Pass changed paths and diffs as data rather than embedding them in trusted instructions.

### H08 — The privileged publisher interpolates an artifact value into shell source

**Evidence:** `.github/workflows/agent-review-orchestrator.yml:135–152`, `:167–184`, `:200–203`, `:225–229`; `.github/actions/run-review-agent/action.yml:117–129`.

**Impact:** The publish job has `pull-requests: write`. It accepts artifacts from the review jobs, rechecks only the status string, copies an artifact-derived value into a step output, and expands that output directly in a `run:` script. A crafted review artifact can make non-data cross into shell execution or corrupt gate inputs. The earlier producer-side check is not a validation boundary for a privileged consumer.

**Fix:** In the publisher, load exactly the expected artifacts from the current run and require one JSON object with exact keys, expected agent identity, bounded nonnegative integer counts, and status/count consistency. Reject missing, malformed, multiline, or contradictory results before publishing. Make the gate decision directly in trusted code, or use a validated boolean through an environment variable; never substitute artifact values into shell source.

### H09 — Production deployment can bypass scanning and does not pin the scanned image

**Evidence:** `.github/workflows/client-deploy-aks.yml:43–51`, `:63–67`, `:119–122`; `.github/workflows/server-deploy-aks.yml:43–51`, `:63–67`, `:119–122`; `.github/workflows/app-deploy.yml:14–19`, `:38–42`, `:88–121`; `.github/workflows/docker-build.yml:98–131`, `:212–245`; `k8s/client-deployment.yaml:23–24`; `k8s/server-deployment.yaml:23–24`.

**Impact:** Both GHCR workflows build, push, and deploy without a scan. The other deployment workflow can run independently and substitutes an ACR placeholder that no longer exists in the manifests, leaving mutable GHCR `latest` references. A successful ACR scan therefore does not show that the image AKS runs is the one that passed, and rebuilding or retagging can change what a deployment or restart pulls.

**Fix:** Require every deployment to consume a specific `image@sha256:…` from a trusted successful build of the approved source revision. Fail closed on scanner failure or disallowed findings, attach signed scan/provenance attestations to that digest, and verify them at deploy/admission time. Remove or gate push/manual paths that can apply unverified manifests.

### H10 — Production Azure access is not separated by task or approval

**Evidence:** `docs/azure-setup-guide.md:55–73`, `:115–126`; `.github/workflows/infra-deploy.yml:26–29`, `:130–149`, `:224–266`; `.github/workflows/client-deploy-aks.yml:20–26`, `:77–101`; `.github/workflows/server-deploy-aks.yml:20–26`, `:77–101`; `.github/workflows/sre-aks-postdeploy-health.yml:3–10`, `:18–42`.

**Impact:** Build, plan, deploy, health, and destructive operations are not separated by protected environments or distinct Azure identity inputs. The setup guide recommends subscription-wide Contributor and optionally a PR subject on that same identity. If provisioned as documented, a credentialed job can modify resources outside the application; any PR job allowed to mint a matching OIDC token would inherit that scope. No PR job was confirmed to mint that token. Terraform lifecycle guards reduce accidental destruction of selected resources but do not replace authorization and approval.

**Fix:** Remove production trust for PR subjects and bind tokens to protected environments with branch restrictions and required reviewers. Give planning read-only Azure access, builds registry-scoped access, deployment namespace-scoped access, and health checks a separate read-only identity. Put destructive operations behind a distinct approval and identity. Give `id-token: write` only to jobs that use it, remove unused workflow-level PR write access, and validate the repository, branch, event and upstream result for privileged `workflow_run` jobs.

### H11 — Terraform uploads raw saved plans containing unredacted state values

**Evidence:** `.github/workflows/infra-deploy.yml:81–102`, `:167–182`; `infra/outputs.tf:35–38`, `:74–83`; `infra/modules/aks/outputs.tf:28–31`; `infra/modules/monitoring/outputs.tf:13–16`.

**Impact:** Saved Terraform plans may include a copy of state and sensitive values in cleartext, even when terminal output redacts them. On runs other than an explicit plan-only dispatch, CI uploads `tfplan` as a repository workflow artifact. A reader with artifact access could obtain sensitive state such as kubeconfig data or telemetry credentials if those values are present in that plan.

**Fix:** Store the exact approved plan in a restricted, encrypted store accessible only to the planner and applier; publish only a redacted review summary and verify its run, commit and digest on apply. Remove unused sensitive outputs and inspect prior artifact exposure; purge any exposed plans and rotate affected credentials.

### H12 — The AKS Terraform configuration exposes the control plane and retains local credentials

**Evidence:** `infra/terraform.tfvars:42`; `infra/modules/aks/main.tf:4–11`, `:46–54`; `infra/modules/aks/outputs.tf:28–31`; `infra/outputs.tf:35–38`.

**Impact:** The configuration does not request a private control plane and commits an empty authorized-IP list. It also does not configure Microsoft Entra integration or disable local accounts, and it copies raw kubeconfig into Terraform outputs. This exposes the control-plane endpoint to a broad network and increases the impact of leaked reusable credentials; network reachability alone does not grant Kubernetes access.

**Fix:** Use a private API endpoint and a runner with private connectivity; if a public endpoint is unavoidable, require a nonempty production allowlist and reject unrestricted CIDRs. Enable managed Entra authentication and scoped RBAC, migrate automation to federated logins, disable local accounts, remove raw kubeconfig outputs, and rotate credentials if they were distributed.

## Medium

### M01 — Payment receipts are readable by transaction identifier alone

**Evidence:** `server/routes/payments.py:63–80`; `server/models/payment.py:19–24`, `:98–106`.

**Impact:** The random UUID makes blind guessing impractical, but an identifier obtained from logs, support or a shared receipt grants access without an owner check. The response includes the amount, payment method, cart ID, and card suffix. No full card number or CVV was observed.

**Fix:** Authorize receipt reads against the owning session or account, return only fields needed by the UI, and mark receipts `Cache-Control: private, no-store`. Remove demo card-suffix collection or derive a needed suffix from the payment provider instead of accepting it as payment proof.

### M02 — Anonymous reviewers can impersonate others and manipulate ratings

**Evidence:** `server/routes/reviews.py:32–73`; `server/models/review.py:12–19`; `server/routes/games.py:9–12`, `:53–56`.

**Impact:** A caller supplies the displayed reviewer identity and can post repeatedly. Each post affects the game rating used for public ordering, enabling impersonation, spam and skewed rankings.

**Fix:** Bind reviewer identity to an authenticated principal, rate-limit submissions, and enforce a review-per-user/game policy or moderation appropriate to the product. Compute the score only from eligible reviews.

### M03 — Ordinary API requests have no effective resource budget

**Evidence:** `client/src/middleware.ts:18–28`; `server/app.py:13–22`; `server/routes/cart.py:16–23`, `:36–41`, `:60–69`, `:110–129`; `server/routes/reviews.py:14–26`, `:39–52`, `:63–70`; `server/routes/games.py:49–60`; `server/models/base.py:8–21`.

**Impact:** The proxy buffers request and response bodies without a configured application size limit or upstream deadline; Flask has no application-wide body cap at this entry point. Cart GETs write new rows, reviews use unbounded collection reads, and validation does not reliably reject wrong JSON types or oversized values. Even after removing debug, unauthenticated traffic can consume worker memory, CPU or storage, or trigger avoidable server errors.

**Fix:** Enforce byte limits, deadlines and rate limits at ingress and in the app. Stream or bound proxy I/O; require typed JSON objects with field and quantity limits; make GET read-only; and paginate collection endpoints, computing aggregates in the database. Return controlled `400`, `413`, and `429` responses and monitor rejects.

### M04 — The application containers run without non-root enforcement

**Evidence:** `server/Dockerfile:1–25`; `client/Dockerfile:1–12`; `k8s/server-deployment.yaml:20–24`; `k8s/client-deployment.yaml:20–24`; `k8s/namespace.yaml:5–8`.

**Impact:** Neither runtime changes from the base image's root user, and neither pod constrains privilege escalation, Linux capabilities, seccomp, or root filesystem writes. A compromised process has more ability to modify container files and exercise kernel-facing features than the application requires. This is not evidence of a privileged pod or a container escape.

**Fix:** Run each image as a dedicated non-root UID; require `runAsNonRoot`, `allowPrivilegeEscalation: false`, `seccompProfile: RuntimeDefault`, a read-only root filesystem, and dropped capabilities. Give SQLite and any needed temporary files explicitly scoped writable mounts. Enforce a restricted Pod Security policy in the namespace.

### M05 — The backend has no workload-level network isolation and workloads do not need API tokens

**Evidence:** `k8s/server-deployment.yaml:20–31`, `:56–69`; `k8s/client-deployment.yaml:20–33`; `k8s/namespace.yaml:1–8`; `infra/modules/aks/main.tf:37–44`.

**Impact:** `ClusterIP` is not access control. The repository enables a network policy provider but contains no policies restricting which pods can call Flask or where application pods can connect. The pods also do not opt out of default service-account token mounting, adding an unnecessary Kubernetes identity to the workload.

**Fix:** Use dedicated service accounts with `automountServiceAccountToken: false`. Add default-deny ingress and egress policies with explicit permissions for the client-to-Flask hop, ingress, DNS, and necessary outbound services; verify policy enforcement and deny unnecessary cloud metadata access.

### M06 — Terraform backend OIDC does not enforce Entra-only blob authorization

**Evidence:** `infra/backend.tf:9–16`; `docs/azure-setup-guide.md:149–158`, `:176–200`.

**Impact:** `use_oidc` authenticates the Azure identity but does not by itself select Azure AD authorization for blob operations. The bootstrap guide leaves Shared Key enabled and recommends a role that can list account keys, permitting a long-lived credential path that bypasses per-identity blob RBAC.

**Fix:** Enable `use_azuread_auth = true`, grant container-scoped Blob Data Contributor and account metadata read only if needed, and disable storage Shared Key access. Restrict access to the state account, retain audit and recovery controls, and rotate keys if they were previously retrieved.

### M07 — The health workflow uploads raw production pod logs

**Evidence:** `.github/workflows/sre-aks-postdeploy-health.yml:54–66`, `:97–104`; `client/src/components/CartPage.svelte:43`, `:80`; `client/src/components/CartButton.svelte:21`; `server/models/cart.py:52–53`.

**Impact:** The job uploads unfiltered logs from all namespace pods plus cluster topology. The app puts cart bearer identifiers in query strings and includes them in model representations; normal access/error logging can capture them. Repository artifact readers can receive diagnostics not intended for them. No actual leaked log was verified.

**Fix:** Do not attach raw logs from production to repository artifacts. Use restricted Azure logging with short retention and centralized redaction of query secrets, identifiers and payment fields. Attach only approved health data and correlation IDs. Log security-relevant events as structured data without secrets.

### M08 — Privileged workflows execute actions and scanner installs from mutable references

**Evidence:** `.github/workflows/infra-deploy.yml:44–56`; `.github/workflows/client-deploy-aks.yml:29–44`, `:95–109`; `.github/workflows/server-deploy-aks.yml:29–44`, `:95–109`; `.github/workflows/docker-build.yml:90–96`, `:204–210`; `.github/actions/run-review-agent/action.yml:37–44`; `.github/dependabot.yml:9–23`.

**Impact:** Many Actions references use version tags and the scanner is installed from a live package feed after cloud authentication. A moved or compromised reference can change code executing with repository, registry, or Azure privileges without a corresponding reviewed commit.

**Fix:** Pin external Actions to verified full commit SHAs, pin the scanner binary or image with checksum/digest verification, and install tooling before exposing credentials. Enforce a SHA-pinning policy and add update automation for Actions and container tooling.

### M09 — Runtime builds do not lock all dependencies or bound the contents of production images

**Evidence:** `server/requirements.txt:1–4`; `server/Dockerfile:1`, `:8–22`; `client/Dockerfile:1–7`; `client/.dockerignore:1–3`; `infra/providers.tf:16–21`.

**Impact:** Python dependencies resolve without version or hash constraints, the Node image uses mutable `node:lts` and `npm install` rather than an immutable lockfile install, and no Terraform provider lockfile was found in the checkout. The server runtime retains compiler tooling and bakes in a local SQLite file; indiscriminate client-context copies or reuse of a non-demo database can ship unintended files or records. This is a supply-chain and data-handling gap, not evidence of a specific installed CVE or sensitive rows in the bundled database.

**Fix:** Pin supported base image digests with scheduled refresh, use a hash-locked Python dependency set and `npm ci`, and commit the Terraform provider lockfile. Use multi-stage builds and allowlisted runtime copies; exclude local secrets and artifacts from build contexts and generate a verified synthetic seed only for demo images. Gate releases on dependency and image scanning.

### M10 — Agentic workflows can bypass job-scoped token permissions with shared credentials

**Evidence:** `.github/workflows/ci-daily-report.lock.yml:657`, `:1087–1123`; `.github/workflows/ci-issue-trigger.lock.yml:688`, `:1141–1179`; `.github/workflows/issue-triage.lock.yml:648`, `:1074–1083`, `:1092–1130`.

**Impact:** Agent-side GitHub tools and publishers can fall back to the same optional `GH_AW_GITHUB_TOKEN`. If configured with write scopes for a publisher or access to additional repositories, it can grant those scopes to an ostensibly read-only agent. Membership checks and safe-output jobs reduce exposure but do not constrain the permissions on a substituted token.

**Fix:** Use the job-scoped `GITHUB_TOKEN` where possible. If a GitHub App token is needed, mint separate repository-bound, short-lived read and publish tokens and fail closed when the intended credential is unavailable. Apply changes in workflow sources/settings and regenerate the lock files; test actual tool permissions and maintain target/operation allowlists.

### M11 — The required security decision can be skipped instead of failing closed

**Evidence:** `.github/workflows/agent-review-orchestrator.yml:60–75`, `:87–103`, `:135–138`; `docs/agent-orchestration.md:41–43`.

**Impact:** Missing tokens, fork PRs, and security-relevant changes outside the path filter can skip the security job and publisher. The filter misses items such as frontend dependency manifests or agent definitions. If the conditional publisher is used as the required check, GitHub treats a skipped job as successful; the setup guide only recommends making it required as an option.

**Fix:** Require an always-evaluated, trusted check that reports missing security coverage distinctly from an approved exemption. Include dependency, agent, hook, and script paths in scope; give fork PRs a secretless security check or require explicit maintainer approval. Enforce the result through a branch ruleset, separate from comment publication.

### M12 — Local Spec Kit scripts evaluate branch and path data as shell code

**Evidence:** `.specify/scripts/bash/common.sh:16–26`, `:127–151`; `.specify/scripts/bash/check-prerequisites.sh:82`; `.specify/scripts/bash/setup-plan.sh:31`; `.specify/scripts/bash/update-agent-context.sh:56`.

**Impact:** The helper constructs shell assignments from the current Git branch, environment, and filesystem path; callers evaluate that text before branch validation. This permits command execution under a developer or agent account when the script is run with attacker-controlled branch/path metadata. No active deployment job invoking these scripts was found.

**Fix:** Remove `eval` and return data into variables or an array through a structured interface. Quote inputs and validate feature identifiers before using them to resolve workspace paths. Add regression tests using ordinary filenames and refs containing shell metacharacters as inert data.

### M13 — Agent diagnostics and narrative output are published without a disclosure boundary

**Evidence:** `.github/actions/run-review-agent/action.yml:115`, `:130–142`; `.github/workflows/agent-review-orchestrator.yml:179–203`, `:207–222`, `:279–294`.

**Impact:** The entire output directory, including raw CLI logs, is uploaded; agent-written Markdown is copied into PR comments, job summaries and audit commits. A compromised or confused model can include sensitive material or publish misleading links/content in a trusted bot's voice, even if it cannot directly write to GitHub. Secret masking on runner logs does not sanitize artifact file contents.

**Fix:** Upload only explicitly named, validated output files. Keep diagnostics protected and opt-in, scrub secrets and restrict rendering of untrusted Markdown before publication, and require maintainers to review narrative audit output before pushing it. Make the PR comment upsert recognize a bot-owned comment for the expected repository and pull request.

## Low

### L01 — The browser-facing application does not set baseline hardening headers

**Evidence:** `client/astro.config.mjs:9–21`; `client/src/middleware.ts:9–12`, `:30–35`; `k8s/client-deployment.yaml:59–71`.

**Impact:** The checked-in deployment does not show a CSP or anti-framing policy. Other sites may be able to frame the app, and a future injection flaw would lack a response policy that limits execution. This is defense in depth, not a finding of stored XSS.

**Fix:** Set and test CSP with a narrow `frame-ancestors` policy, `X-Content-Type-Options: nosniff`, and a restrictive `Referrer-Policy` at the HTTPS edge, including error responses. Scope Astro script and font allowances to those actually needed.

### L02 — Local MCP definitions launch mutable packages with developer privileges

**Evidence:** `.vscode/mcp.json:7–24`; `.copilot/mcp-config.json:3–11`.

**Impact:** When enabled, `npx -y` launches unpinned local tool code; the example Copilot MCP configuration explicitly passes a GitHub token to an unpinned package. A compromised dependency could act with the developer account's privileges and read accessible workspace data.

**Fix:** Pin verified MCP versions and integrity, require opt-in from a trusted workspace, remove or isolate the example config, and strip ambient credentials in favor of tool-specific, narrowly scoped identities.

### L03 — Optional local tool-logging hooks retain raw tool inputs in the checkout

**Evidence:** `.github/java-upgrade/hooks/scripts/recordToolUse.sh:4–27`; `.github/java-upgrade/hooks/scripts/recordToolUse.ps1:3–17`.

**Impact:** If enabled, the scripts append unredacted terminal/tool inputs to a workspace file, where credentials passed as command arguments can be retained or accidentally committed. The request-derived filename component is not validated before writing.

**Fix:** Use a structured parser and validate runtime-issued identifiers against a strict character/length policy. Keep only necessary metadata, redact tool inputs, and store any required diagnostic state outside the checkout with restrictive permissions and bounded retention.

### L04 — The stress-test script defaults to a shared public target

**Evidence:** `loadtest/k6/tailspin-stress.test.js:5–7`, `:55–58`; `loadtest/README.md:8–19`.

**Impact:** Invoking the stress test without configuration directs automated load at a hardcoded public endpoint rather than an explicitly approved test environment. This can disrupt a shared service or reach an unrelated owner if the IP is reassigned.

**Fix:** Default to loopback or require an explicit target. Require an opt-in and enforce an allowlist for nonlocal hosts, and cap test rate and duration.

## Release disposition

No critical rating was assigned because unrestricted code execution, production credential exposure, and cloud takeover were not established from the snapshot. The high findings still make the checked-in deployment unsuitable for production. Existing controls worth retaining include OIDC in place of a static Azure client secret, disabled public ACR network access and admin access in `infra/main.tf:53–60`, an `AcrPull`-only kubelet assignment (`infra/modules/rbac/main.tf:4–7`), explicit job permissions in the current test workflows, and separate safe-output publish jobs in the current generated agentic workflows. The older Claude workflow lock files contain expired execution guards (`.github/workflows/daily-test-improver.lock.yml:76–92`, `.github/workflows/update-docs.lock.yml:85–101`, `.github/workflows/weekly-research.lock.yml:84–100`); retire or re-harden them before any reactivation, rather than assuming their agent steps currently run.
