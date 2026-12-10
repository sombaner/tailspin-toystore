#!/usr/bin/env bash
# Download and verify agent evidence from an Agent Review Orchestrator run for post-hoc analysis.
#
# Usage:
#   scripts/download-agent-evidence.sh [RUN_ID] [--repo OWNER/REPO] [--dir PATH] [--audit-org ORG]
#
#   RUN_ID       Orchestrator run to inspect (default: the latest executed agent-review-orchestrator.yml run).
#   --repo       Repository (default: the current gh repository).
#   --dir        Download directory (default: ./agent-evidence/<RUN_ID>).
#   --audit-org  Also query the organization audit log for artifact deletions (action:artifact.destroy).
#                Requires an organization on GitHub Enterprise Cloud and a token with read:audit_log.
#
# Requires: gh (authenticated), jq, and sha256sum or shasum.
set -euo pipefail

run_id=""
repo=""
dir=""
audit_org=""
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) repo="$2"; shift 2 ;;
    --dir) dir="$2"; shift 2 ;;
    --audit-org) audit_org="$2"; shift 2 ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) run_id="$1"; shift ;;
  esac
done

repo="${repo:-$(gh repo view --json nameWithOwner -q .nameWithOwner)}"
if [ -z "$run_id" ]; then
  # Latest run that actually executed (skips runs awaiting approval, which have no artifacts).
  run_id=$(gh run list -R "$repo" --workflow agent-review-orchestrator.yml --status completed --limit 30 \
    --json databaseId,conclusion -q '[.[] | select(.conclusion == "success" or .conclusion == "failure")][0].databaseId // empty')
fi
[ -n "$run_id" ] || { echo "No orchestrator run found in $repo." >&2; exit 1; }
dir="${dir:-agent-evidence/$run_id}"

if command -v sha256sum >/dev/null 2>&1; then checksum=(sha256sum -c --quiet); else checksum=(shasum -a 256 -c --quiet); fi

echo "Run:      $(gh run view "$run_id" -R "$repo" --json displayTitle,conclusion,url -q '"\(.displayTitle) [\(.conclusion)] \(.url)"')"
echo "Download: $dir"
mkdir -p "$dir"
gh run download "$run_id" -R "$repo" -D "$dir"

echo ""
echo "Integrity (SHA256SUMS):"
for sums in "$dir"/*/SHA256SUMS; do
  [ -f "$sums" ] || continue
  artifact_dir=$(dirname "$sums")
  if (cd "$artifact_dir" && "${checksum[@]}" SHA256SUMS); then
    echo "  OK        $(basename "$artifact_dir")"
  else
    echo "  MODIFIED  $(basename "$artifact_dir")"
  fi
done

evidence="$dir/agent-orchestration-evidence/orchestration.json"
if [ -f "$evidence" ]; then
  echo ""
  jq -r '"Decision: \(.decision.gate) — \(.decision.rationale)\nNext owner: \(.decision.nextOwner)\n"' "$evidence"
  jq -r '["AGENT","OWNER","STATUS","CRIT","HIGH","MED","LOW","MODEL","EXIT"],
         (.agents[] | [.agent, .owner, .status, .critical, .high, .medium, .low,
                       (.provenance.agent.model // "-"), (.provenance.execution.exitCode // "-")])
         | @tsv' "$evidence" | column -t -s $'\t'
else
  echo ""
  echo "agent-orchestration-evidence is missing. If it was deleted, check the audit log with --audit-org." >&2
fi

if [ -n "$audit_org" ]; then
  echo ""
  echo "Artifact deletions (action:artifact.destroy) for $repo:"
  gh api -X GET "/orgs/$audit_org/audit-log" \
    -f phrase="action:artifact.destroy repo:$repo" -f per_page=50 \
    -q '.[] | "\(.["@timestamp"] / 1000 | todate)  \(.actor)  \(.repo)  \(.name // .artifact_name // "-")"' \
    || echo "Audit log query failed (requires GitHub Enterprise Cloud and read:audit_log)." >&2
fi
