#!/usr/bin/env bash
# Is this PR a pin refresh that may be merged without a human reading it?
# ACCEPT (exit 0) only if ALL of these hold, otherwise REJECT (exit 1) with the reason:
#   * head branch is chore/refresh-pins-YYYYMMDD, in this repository (not a fork), base is main
#   * not a draft; open (unless REQUIRE_OPEN=0, used to test against merged PRs)
#   * exactly ONE file changed: pins.hcl
#   * the diff changes ONLY sha256 digests: every removed line has an added line that is
#     identical once digests are masked. A changed tag, key, version or any other edit fails.
# So a human adding a commit to the branch, or an unexpected edit, can never be auto-merged.
#   GH_REPO=<owner>/<repo> scripts/pins-pr-is-safe.sh <pr-number>
# Test hooks: PR_JSON / FILES_JSON replace the two API calls.
set -euo pipefail
pr=${1:?usage: pins-pr-is-safe.sh <pr-number>}
repo=${GH_REPO:?set GH_REPO=<owner>/<repo>}
require_open=${REQUIRE_OPEN:-1}

reject() { echo "REJECT: $*"; exit 1; }

pr_json=${PR_JSON:-$(gh api "repos/$repo/pulls/$pr")}
files_json=${FILES_JSON:-$(gh api --paginate "repos/$repo/pulls/$pr/files" | jq -s 'add')}

branch=$(jq -r .head.ref <<<"$pr_json")
[[ "$branch" =~ ^chore/refresh-pins-[0-9]{8}$ ]] || reject "branch '$branch' is not chore/refresh-pins-YYYYMMDD"
[[ "$(jq -r .head.repo.full_name <<<"$pr_json")" == "$repo" ]] || reject "head is not in $repo (fork?)"
[[ "$(jq -r .base.ref <<<"$pr_json")" == main ]] || reject "base is not main"
[[ "$(jq -r .draft <<<"$pr_json")" == false ]] || reject "PR is a draft"
if [[ "$require_open" == 1 ]]; then
  [[ "$(jq -r .state <<<"$pr_json")" == open ]] || reject "PR is not open"
fi

[[ "$(jq 'length' <<<"$files_json")" == 1 ]] || reject "$(jq 'length' <<<"$files_json") files changed, expected only pins.hcl"
[[ "$(jq -r '.[0].filename' <<<"$files_json")" == pins.hcl ]] || reject "changed file is $(jq -r '.[0].filename' <<<"$files_json"), expected pins.hcl"

patch=$(jq -r '.[0].patch // empty' <<<"$files_json")
[[ -n "$patch" ]] || reject "no patch available (diff too large?)"

mask() { sed -E 's/sha256:[0-9a-f]{64}/sha256:DIGEST/g'; }
removed=$(grep -E '^-' <<<"$patch" | cut -c2- || true)
added=$(grep -E '^\+' <<<"$patch" | cut -c2- || true)
[[ -n "$removed" && -n "$added" ]] || reject "diff has no removed/added lines"
# every changed line must carry a digest, else it is a non-digest edit
if grep -vq 'sha256:[0-9a-f]\{64\}' <<<"$removed"; then reject "a removed line has no digest (non-digest edit)"; fi
if grep -vq 'sha256:[0-9a-f]\{64\}' <<<"$added";   then reject "an added line has no digest (non-digest edit)"; fi
[[ "$(mask <<<"$removed" | sort)" == "$(mask <<<"$added" | sort)" ]] || reject "diff changes more than digests (tag/key/version differs)"

echo "ACCEPT: #$pr ($branch) changes only $(grep -c . <<<"$removed") digests in pins.hcl"
