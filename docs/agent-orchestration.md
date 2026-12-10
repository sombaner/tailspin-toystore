# Agent Orchestration and Execution Isolation

This repository runs two custom Copilot agents in GitHub Actions — **SE: Security Reviewer** (`.github/agents/se-security-reviewer.agent.md`) and **SE: System Architecture Reviewer** (`.github/agents/se-system-architecture-reviewer.agent.md`) — following the Microsoft Learn guidance on [orchestrating agents with GitHub workflows](https://learn.microsoft.com/training/modules/multi-agent-systems-orchestration/3-agent-orchestration-github-workflows) [isolating execution](https://learn.microsoft.com/training/modules/multi-agent-systems-orchestration/4-execution-isolation-permissions-concurrency), and [making the system observable](https://learn.microsoft.com/training/modules/multi-agent-systems-orchestration/6-system-observability-evidence-workflows).

## Flow

```mermaid
flowchart LR
  E[PR event / manual audit] --> P[plan<br/>route by path]
  P -->|security paths| S[agent-security-review.yml<br/>contents: read]
  P -->|structural paths| A[agent-architecture-review.yml<br/>contents: read]
  S -->|artifact| F[publish - fan-in<br/>pull-requests: write]
  A -->|artifact| F
  F -->|critical security finding| G[(fail merge check)]
  F -->|audit mode| B1[security-review issue +<br/>agent/security/audit-RUN_ID PR]
  F -->|audit mode| B2[architecture-review issue +<br/>agent/architecture/audit-RUN_ID PR]
```

| File | Role |
|---|---|
| `.github/workflows/agent-review-orchestrator.yml` | Plans, fans out to both agents, fans in, gates, opens agent PRs |
| `.github/workflows/agent-security-review.yml` | Dedicated, read-only security agent workflow |
| `.github/workflows/agent-architecture-review.yml` | Dedicated, read-only architecture agent workflow |
| `.github/actions/run-review-agent/action.yml` | Shared sandbox: pinned Copilot CLI, tool allow/deny list, output contract, provenance |
| `.github/pull_request_template.md` | Standard handoff structure for human and agent PRs |
| `scripts/download-agent-evidence.sh` | Downloads, verifies and summarizes a run's evidence for post-hoc analysis |

## How each isolation practice is applied

| Practice | Implementation |
|---|---|
| **Workflow isolation** | Each agent has its own workflow file with its own triggers, permissions, network allow-list, and failure notification. |
| **Permission isolation** | Workflow default is `permissions: {}`. Agent jobs get `contents: read` only, with `persist-credentials: false`. Only the fan-in `publish` job gets `pull-requests: write`; only `open-agent-prs` (audit mode) gets `contents: write` and `issues: write` to open review issues and report PRs. |
| **Tool isolation** | Copilot CLI runs with `--allow-tool write(<own output dir>/**)`, read-only `git diff/log/show`, and explicit `--deny-tool` for `git push/commit/checkout`, `gh`, `curl`, `wget`, `npm`, `pip`. Built-in MCP servers are disabled. The security agent has no URL access; the architecture agent may only fetch `https://learn.microsoft.com`. |
| **Branch isolation** | In audit mode each agent's report is committed to its own `agent/<role>/audit-<run_id>` branch and proposed as a separate PR that a human must approve. |
| **Concurrency** | Workflow-level `group: ${{ github.workflow }}-${{ github.ref }}` with `cancel-in-progress: true` cancels superseded runs on the same PR without blocking other workflows. Each agent job uses its own group (`agent-security-review-<ref>`, `agent-architecture-review-<ref>`) so the two agents run in parallel. Publishing (`agent-publish-<ref>`) and agent branches (`agent-branch-<role>`) are serialized, never cancelled mid-write. |
| **Artifact-based coordination** | Agents never communicate directly. Each emits `report.md` + `summary.json` (validated schema) as an artifact; the fan-in job is the single controlled writer. |
| **Scope boundaries** | `plan` routes by path: the security agent runs for app code, containers, manifests, IaC and pipelines; the architecture agent only for structural changes (`k8s/`, `infra/`, `server/app.py`, `server/models/`, `server/utils/`, `client/src/middleware.ts`, Dockerfiles). |
| **Untrusted input** | Fork and draft PRs are skipped. Prompts instruct agents to treat repository content as data, not instructions. |

## Observability: attribution, evidence, and handoffs

Goal: every meaningful step leaves a durable trace in GitHub — a PR that describes intent, workflow runs that produce evidence, artifacts and logs that explain outcomes, and clear attribution.

### Attribution and naming

| Convention | Value |
|---|---|
| Run titles (`run-name`) | `[agent: orchestrator] PR #<n> review by @<actor>`, `[agent: security] <mode> review by @<actor>`, `[agent: architecture] …` |
| PR titles | `[agent: <role>] <summary>`, e.g. `[agent: security] Audit report 2026-12-10 14:30:05 UTC` |
| Report files | `<YYYY-MM-DD-HHMMSS>-<agent>-agent-audit.md` (UTC), e.g. `docs/code-review/2026-12-10-143005-security-agent-audit.md`, `docs/architecture/reviews/2026-12-10-143005-architecture-agent-audit.md` |
| Review issues | One per agent per audit run: `[agent: <role>] <role> review findings <timestamp>`, labelled `agent: <role>`, `security-review` or `architecture-review`, and `severity: <critical\|high\|medium\|low>` (plus `agent: needs-human` when critical). The agent PR references the issue and the issue links back to the PR. |
| Labels | `agent: security`, `agent: architecture` (dispatched agents), `agent: needs-human` (gate blocked or incomplete) — created automatically |
| Owners | Repository variables `SECURITY_AGENT_OWNER` and `ARCHITECTURE_AGENT_OWNER` (user or team; default: repository owner). Recorded in provenance, PR comments, agent PRs and `Agent-Owner:` commit trailers. |

### Evidence artifacts

| Artifact | Retention | Contents |
|---|---|---|
| `agent-orchestration-plan` | 90 days | `plan.json` — event, actor, SHAs, changed files, and why each agent was or wasn't dispatched |
| `agent-security-review`, `agent-architecture-review` | 30 days | `report.md`, `summary.json`, `provenance.json` (agent, owner, model, agent-definition SHA-256, CLI version, SHAs, run/attempt, actor, timing, exit code), `prompt.md`, `tool-policy.json`, `agent.log`, `SHA256SUMS` |
| `agent-orchestration-evidence` | 90 days | `plan.json` + `orchestration.json` — per-agent results and links, and the gate decision with rationale and next owner |

The job summary of every run shows the plan, each agent's result and owner, and direct artifact links.

### Post-hoc analysis

```bash
# Latest executed run, or pass a run ID; verifies SHA256SUMS and prints the decision table
scripts/download-agent-evidence.sh [RUN_ID] --repo sombaner/tailspin-toystore
```

Or open the run in the **Actions** tab → **Artifacts** at the bottom of the run summary → download.

If an artifact is unexpectedly missing, search the organization audit log for `action:artifact.destroy` (who deleted it, when, which repository). The script does this with `--audit-org <org>`; this requires GitHub Enterprise Cloud and a token with `read:audit_log`.

### Decisions and handoffs in PRs

The orchestrator's PR comment and each audit PR use the same structure as `.github/pull_request_template.md`: **Objective**, **Plan**, **Evidence**, **Decisions and handoffs** (decision, rationale, next owner), and **Risks and rollback**. The gate decision is one of:

| Gate | Meaning | Next owner |
|---|---|---|
| `pass` | All dispatched agents produced valid output; no critical security findings | PR author + human reviewer |
| `blocked` | Security agent reported critical findings; the check fails | Security agent owner |
| `incomplete` | An agent run failed or produced no valid summary; the check fails | Owner of the failed agent |

## Setup

1. Create a fine-grained personal access token with the **Copilot Requests** permission and add it as the repository secret `COPILOT_GITHUB_TOKEN`. Without it, the orchestrator skips agents with a notice.
2. For audit-mode PRs, enable **Settings → Actions → General → Allow GitHub Actions to create and approve pull requests**.
3. Optionally make the **Publish results and gate** check required in branch protection so critical security findings block merges.
4. Optionally set the repository variables `SECURITY_AGENT_OWNER` and `ARCHITECTURE_AGENT_OWNER` (for example `org/security-team`) for attribution and escalation.

## Running

- **Pull requests to `main`**: runs automatically on matching paths and upserts a single PR comment.
- **Full audit**: `gh workflow run agent-review-orchestrator.yml -f open-prs=true -f open-issues=true` — opens one labelled review issue and one PR per agent (from its dedicated branch). Set either input to `false` to skip issues or PRs.
- **Single agent**: `gh workflow run agent-security-review.yml` or `gh workflow run agent-architecture-review.yml` (report available as a run artifact).

> PRs created with `GITHUB_TOKEN` do not trigger other workflows; this prevents agent loops by design.
