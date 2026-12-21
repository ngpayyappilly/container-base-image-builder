#!/usr/bin/env bash
# Merge a bot-opened pin-refresh PR once ITS OWN pipeline run is green, then publish.
#   GH_REPO=<owner>/<repo> GH_TOKEN=... scripts/auto-merge-pins.sh <pr-number>
#
# Why not GitHub's built-in auto-merge: it needs branch protection with required status checks to
# wait for CI; without them it merges at once. Here the PR's checks are the build.yml run that
# refresh-pins dispatched on the branch, so this script waits for exactly that run.
#
# Merges only if ALL hold (otherwise it comments on the PR and leaves it for a human, exit 0):
#   1. AUTO_MERGE is not "false"            (kill switch: repository variable AUTO_MERGE_PINS=false)
#   2. pins-pr-is-safe.sh accepts the PR    (only pins.hcl, only sha256 digests changed)
#   3. the build.yml workflow_dispatch run for the PR's head commit finished with "success"
#      (lint + verify + CVE gate for every language)
#   4. the PR head did not move while we waited, and the merge uses that exact sha
# After merging it dispatches build.yml on main: a merge made with GITHUB_TOKEN does NOT fire the
# push trigger, so without this the new pins would sit unpublished until the next weekly run.
# It then closes older still-open refresh-pins PRs as superseded.
#
# Env: TIMEOUT_MIN (60) POLL_SEC (30) FIND_SEC (300) REQUIRE_OPEN (1) DRY_RUN RUN_ID (test hook)
set -euo pipefail
pr=${1:?usage: auto-merge-pins.sh <pr-number>}
repo=${GH_REPO:?set GH_REPO=<owner>/<repo>}
here=$(cd "$(dirname "$0")" && pwd)
timeout_min=${TIMEOUT_MIN:-60}; poll=${POLL_SEC:-30}; find_sec=${FIND_SEC:-300}
dry=${DRY_RUN:-}

act() { if [[ -n "$dry" ]]; then echo "[dry-run] $*"; else "$@"; fi; }
say() { # comment on the PR (and echo)
  echo "$*"
  act gh api -X POST "repos/$repo/issues/$pr/comments" -f body="auto-merge: $*" >/dev/null
}

if [[ "${AUTO_MERGE:-}" == false ]]; then echo "auto-merge disabled (AUTO_MERGE_PINS=false); leaving PR #$pr for a human"; exit 0; fi

# 2. the diff and the PR itself must be exactly what the refresh job produces
if ! verdict=$(GH_REPO=$repo "$here/pins-pr-is-safe.sh" "$pr" 2>&1); then say "NOT merged: $verdict"; exit 0; fi
echo "$verdict"

head_sha=$(gh api "repos/$repo/pulls/$pr" --jq .head.sha)
branch=$(gh api "repos/$repo/pulls/$pr" --jq .head.ref)

# 3a. find the pipeline run that refresh-pins dispatched for this exact commit
run_id=${RUN_ID:-}
deadline=$(( $(date +%s) + find_sec ))
while [[ -z "$run_id" ]]; do
  run_id=$(gh api "repos/$repo/actions/workflows/build.yml/runs?branch=$branch&event=workflow_dispatch&per_page=10" \
           --jq "[.workflow_runs[] | select(.head_sha==\"$head_sha\")][0].id // empty")
  [[ -n "$run_id" ]] && break
  (( $(date +%s) < deadline )) || { say "NOT merged: no build.yml run found for $head_sha within ${find_sec}s"; exit 0; }
  sleep "$poll"
done
echo "waiting for build.yml run $run_id on $branch ($head_sha)"

# 3b. wait for it to finish
deadline=$(( $(date +%s) + timeout_min * 60 ))
while :; do
  read -r status conclusion run_sha url < <(gh api "repos/$repo/actions/runs/$run_id" --jq '[.status, (.conclusion // "-"), .head_sha, .html_url] | @tsv')
  [[ "$status" == completed ]] && break
  (( $(date +%s) < deadline )) || { say "NOT merged: pipeline run still $status after ${timeout_min} min ($url)"; exit 0; }
  sleep "$poll"
done
[[ "$run_sha" == "$head_sha" ]] || { say "NOT merged: run $run_id tested $run_sha, not the PR head $head_sha"; exit 0; }
[[ "$conclusion" == success ]]  || { say "NOT merged: pipeline run finished '$conclusion' ($url). Needs a human."; exit 0; }

# 4. nothing may have changed meanwhile: re-run the safety check and re-read the head
if ! verdict=$(GH_REPO=$repo "$here/pins-pr-is-safe.sh" "$pr" 2>&1); then say "NOT merged (re-check): $verdict"; exit 0; fi
now_sha=$(gh api "repos/$repo/pulls/$pr" --jq .head.sha)
[[ "$now_sha" == "$head_sha" ]] || { say "NOT merged: PR head moved from $head_sha to $now_sha while waiting"; exit 0; }

title=$(gh api "repos/$repo/pulls/$pr" --jq .title)
echo "pipeline green ($url); merging #$pr at $head_sha"
if ! out=$(act gh api -X PUT "repos/$repo/pulls/$pr/merge" -f merge_method=squash -f sha="$head_sha" \
           -f commit_title="$title (#$pr)" 2>&1); then
  say "NOT merged: GitHub refused the merge (branch protection? conflict?): $(tr '\n' ' ' <<<"$out" | cut -c1-300)"
  exit 0
fi
echo "$out" | head -3
say "merged at $head_sha after pipeline run $run_id passed ($url). Publishing from main next."

# GITHUB_TOKEN merges do not trigger `push`, so start the publish ourselves
act gh api -X POST "repos/$repo/actions/workflows/build.yml/dispatches" -f ref=main

# tidy up: this branch, and older refresh PRs that this one makes obsolete
act gh api -X DELETE "repos/$repo/git/refs/heads/$branch" >/dev/null 2>&1 || true
for other in $(gh api "repos/$repo/pulls?state=open&per_page=100" \
               --jq ".[] | select(.number != $pr) | select(.head.ref | test(\"^chore/refresh-pins-[0-9]{8}\$\")) | .number"); do
  act gh api -X POST "repos/$repo/issues/$other/comments" -f body="Superseded by #$pr (newer pin refresh, merged). Closing." >/dev/null
  act gh api -X PATCH "repos/$repo/pulls/$other" -f state=closed >/dev/null
  echo "closed superseded PR #$other"
done
