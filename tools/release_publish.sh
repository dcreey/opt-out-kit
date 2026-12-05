#!/bin/bash
# Run by .github/workflows/release.yml for a pushed tag: publishes the GitHub release only once the tag's commit passed CI and Integration.
# Needs GH_TOKEN, REPO, TAG and SHA in the environment (the workflow gives them; the tag name is never put into a command as code).
set -euo pipefail

fail() { echo "::error::$*"; exit 1; }

# The tag: v<major>.<minor>[.<patch>]-<build>, for a commit on main, whose build is the one the app carries.
[[ "$TAG" =~ ^v([0-9]+\.[0-9]+(\.[0-9]+)?)-([0-9]+)$ ]] || fail "the tag $TAG is not v<version>-<build> (such as v1.0-71)"
version="${BASH_REMATCH[1]}"; build="${BASH_REMATCH[3]}"
git fetch --quiet origin main
git merge-base --is-ancestor "$SHA" origin/main || fail "$TAG points at ${SHA:0:7}, which is not on main"
app_build=$(sed -n "s/^ *CFBundleVersion: '\([0-9]*\)'.*/\1/p" project.yml | head -1)
[ "$app_build" = "$build" ] || fail "$TAG says build $build, but project.yml at ${SHA:0:7} is build $app_build"

# The latest run of a workflow for this commit: "<status> <conclusion> <id> <url>", or nothing.
latest() {
  gh api "repos/$REPO/actions/workflows/$1/runs?head_sha=$SHA&per_page=20" \
    --jq '.workflow_runs | sort_by(.created_at) | last | select(. != null) | "\(.status) \(.conclusion) \(.id) \(.html_url)"'
}

# Waits up to $2 minutes for the workflow's latest run for this commit to finish, and fails unless it succeeded. With "rerun", a run whose only failures
# are jobs GitHub never gave a machine (when macOS machines are short, a job is cancelled after 15 minutes "not acquired by Runner"; the other UI test
# shards then fail waiting for shard 0's build) has those jobs run again, up to 3 times. A test that failed is never run again.
wait_for() {
  local wf="$1" minutes="$2" rerun="${3:-}" run="" reruns=0 id
  for _ in $(seq 1 "$minutes"); do
    run=$(latest "$wf" || true)
    case "$run" in
      "completed success "*) echo "$wf passed for ${SHA:0:7}: ${run##* }"; return 0 ;;
      completed\ *)
        id=$(echo "$run" | cut -d' ' -f3)
        if [ -n "$rerun" ] && [ "$reruns" -lt 3 ] && [ "$(no_machine "$id")" = true ]; then
          reruns=$((reruns + 1))
          echo "$wf: GitHub gave no machine to some jobs of ${run##* }; running them again ($reruns of 3)"
          gh api -X POST "repos/$REPO/actions/runs/$id/rerun-failed-jobs" >/dev/null || fail "could not run the jobs of ${run##* } again"
          for _ in $(seq 1 10); do sleep 30; case "$(latest "$wf" || true)" in completed\ *) ;; *) break ;; esac; done
          continue
        fi
        fail "$wf did not pass for ${SHA:0:7}: $run" ;;
    esac
    sleep 60
  done
  fail "$wf did not finish for ${SHA:0:7} within $minutes minutes (${run:-no run})"
}

# "true" when every job of run $1 that did not pass either never had a machine or failed only waiting for shard 0's build.
no_machine() {
  gh api "repos/$REPO/actions/runs/$1/jobs?per_page=50" --jq '[.jobs[] | select(.conclusion == "failure" or .conclusion == "cancelled")]
    | length > 0 and all((.runner_name // "") == ""
      or ([.steps[]? | select(.conclusion == "failure") | .name] | length > 0 and all(startswith("Wait for shard 0"))))'
}

wait_for ci.yml 90

# Integration: reuse a run for this commit that is going (any state but completed, "requested" included), passed, or failed only for want of machines; a push to an integration/... branch
# counts. A run started a moment ago may not be listed yet, so a commit with none going is asked about again a minute later before one is started: two runs
# at once would compete for the few macOS machines (on 2026-12-04 one started on the tag beside one for the branch, and neither got all its machines).
# A run that failed only for want of machines is reused too: wait_for runs its jobs again.
going() {
  local run; run=$(latest integration.yml || true)
  case "$run" in
    "completed success "*) return 0 ;;
    "") return 1 ;;
    completed\ *) [ "$(no_machine "$(echo "$run" | cut -d' ' -f3)")" = true ] ;;
    *) return 0 ;;
  esac
}
if going || { sleep 60; going; }; then
  echo "Integration for ${SHA:0:7} already: $(latest integration.yml)"
else
  echo "Starting Integration on $TAG"
  gh workflow run integration.yml --repo "$REPO" --ref "$TAG"
  sleep 20
fi
wait_for integration.yml 300 rerun

gh release create "$TAG" --repo "$REPO" --verify-tag --title "Exnay $version (build $build)" --generate-notes \
  --notes "App Store release of build $build. CI and Integration passed for ${SHA:0:7}."
echo "Published $TAG"
