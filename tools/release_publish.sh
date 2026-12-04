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

# The latest run of a workflow for this commit: "<status> <conclusion> <url>", or nothing.
latest() {
  gh api "repos/$REPO/actions/workflows/$1/runs?head_sha=$SHA&per_page=20" \
    --jq '.workflow_runs | sort_by(.created_at) | last | select(. != null) | "\(.status) \(.conclusion) \(.html_url)"'
}

# Waits up to $2 minutes for the workflow's latest run for this commit to finish, and fails unless it succeeded.
wait_for() {
  local wf="$1" minutes="$2" run=""
  for _ in $(seq 1 "$minutes"); do
    run=$(latest "$wf" || true)
    case "$run" in
      "completed success "*) echo "$wf passed for ${SHA:0:7}: ${run##* }"; return 0 ;;
      completed\ *) fail "$wf did not pass for ${SHA:0:7}: $run" ;;
    esac
    sleep 60
  done
  fail "$wf did not finish for ${SHA:0:7} within $minutes minutes (${run:-no run})"
}

wait_for ci.yml 90

# Integration: reuse a run for this commit that is going or passed (a push to an integration/... branch counts); otherwise start one on the tag.
run=$(latest integration.yml || true)
case "$run" in
  "completed success "* | queued\ * | in_progress\ * | waiting\ * | pending\ *) echo "Integration for ${SHA:0:7} already: $run" ;;
  *)
    echo "Starting Integration on $TAG"
    gh workflow run integration.yml --repo "$REPO" --ref "$TAG"
    sleep 20 ;;
esac
wait_for integration.yml 300

gh release create "$TAG" --repo "$REPO" --verify-tag --title "Exnay $version (build $build)" --generate-notes \
  --notes "App Store release of build $build. CI and Integration passed for ${SHA:0:7}."
echo "Published $TAG"
