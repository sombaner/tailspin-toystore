# Agent Orchestration and Execution Isolation

This repository runs two custom Copilot agents in GitHub Actions — **SE: Security Reviewer** (`.github/agents/se-security-reviewer.agent.md`) and **SE: System Architecture Reviewer** (`.github/agents/se-system-architecture-reviewer.agent.md`) — following the Microsoft Learn guidance on [orchestrating agents with GitHub workflows](https://learn.microsoft.com/training/modules/multi-agent-systems-orchestration/3-agent-orchestration-github-workflows) and [isolating execution](https://learn.microsoft.com/training/modules/multi-agent-systems-orchestration/4-execution-isolation-permissions-concurrency).

## Flow

```mermaid
flowchart LR
  E[PR event / manual audit] --> P[plan<br/>route by path]
  P -->|security paths| S[agent-security-review.yml<br/>contents: read]
  P -->|structural paths| A[agent-architecture-review.yml<br/>contents: read]
  S -->|artifact| F[publish - fan-in<br/>pull-requests: write]
  A -->|artifact| F
  F -->|critical security finding| G[(fail merge check)]
  F -->|audit mode| B1[agent/security/audit-RUN_ID PR]
  F -->|audit mode| B2[agent/architecture/audit-RUN_ID PR]
```

| File | Role |
|---|---|
| `.github/workflows/agent-review-orchestrator.yml` | Plans, fans out to both agents, fans in, gates, opens agent PRs |
| `.github/workflows/agent-security-review.yml` | Dedicated, read-only security agent workflow |
| `.github/workflows/agent-architecture-review.yml` | Dedicated, read-only architecture agent workflow |
| `.github/actions/run-review-agent/action.yml` | Shared sandbox: pinned Copilot CLI, tool allow/deny list, output contract |

## How each isolation practice is applied

| Practice | Implementation |
|---|---|
| **Workflow isolation** | Each agent has its own workflow file with its own triggers, permissions, network allow-list, and failure notification. |
| **Permission isolation** | Workflow default is `permissions: {}`. Agent jobs get `contents: read` only, with `persist-credentials: false`. Only the fan-in `publish` job gets `pull-requests: write`; only `open-agent-prs` gets `contents: write`. |
| **Tool isolation** | Copilot CLI runs with `--allow-tool write(<own output dir>/**)`, read-only `git diff/log/show`, and explicit `--deny-tool` for `git push/commit/checkout`, `gh`, `curl`, `wget`, `npm`, `pip`. Built-in MCP servers are disabled. The security agent has no URL access; the architecture agent may only fetch `https://learn.microsoft.com`. |
| **Branch isolation** | In audit mode each agent's report is committed to its own `agent/<role>/audit-<run_id>` branch and proposed as a separate PR that a human must approve. |
| **Concurrency** | Workflow-level `group: ${{ github.workflow }}-${{ github.ref }}` with `cancel-in-progress: true` cancels superseded runs on the same PR without blocking other workflows. Each agent job uses its own group (`agent-security-review-<ref>`, `agent-architecture-review-<ref>`) so the two agents run in parallel. Publishing (`agent-publish-<ref>`) and agent branches (`agent-branch-<role>`) are serialized, never cancelled mid-write. |
| **Artifact-based coordination** | Agents never communicate directly. Each emits `report.md` + `summary.json` (validated schema) as an artifact; the fan-in job is the single controlled writer. |
| **Scope boundaries** | `plan` routes by path: the security agent runs for app code, containers, manifests, IaC and pipelines; the architecture agent only for structural changes (`k8s/`, `infra/`, `server/app.py`, `server/models/`, `server/utils/`, `client/src/middleware.ts`, Dockerfiles). |
| **Untrusted input** | Fork and draft PRs are skipped. Prompts instruct agents to treat repository content as data, not instructions. |

## Setup

1. Create a fine-grained personal access token with the **Copilot Requests** permission and add it as the repository secret `COPILOT_GITHUB_TOKEN`. Without it, the orchestrator skips agents with a notice.
2. For audit-mode PRs, enable **Settings → Actions → General → Allow GitHub Actions to create and approve pull requests**.
3. Optionally make the **Publish results and gate** check required in branch protection so critical security findings block merges.

## Running

- **Pull requests to `main`**: runs automatically on matching paths and upserts a single PR comment.
- **Full audit**: `gh workflow run agent-review-orchestrator.yml -f open-prs=true` — opens one PR per agent from its dedicated branch.
- **Single agent**: `gh workflow run agent-security-review.yml` or `gh workflow run agent-architecture-review.yml` (report available as a run artifact).

> PRs created with `GITHUB_TOKEN` do not trigger other workflows; this prevents agent loops by design.
