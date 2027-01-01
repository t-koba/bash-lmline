#!/usr/bin/env bash
set -euo pipefail

# Reuse only the newest completed manual CI run on the configured CI branch,
# for this exact commit, when the whole required matrix is present and green.
# Any incomplete, changed, or unavailable evidence falls back to the full CI.
: "${GITHUB_OUTPUT:?}"
reusable=false
api=${GITHUB_API_URL:-}
api=${api%/}
repository=${GITHUB_REPOSITORY:-}
sha=${GITHUB_SHA:-}
branch=${CI_VERIFICATION_BRANCH:-}
token=${GITHUB_TOKEN:-}

if [[ -n $api && -n $repository && -n $sha && -n $branch && -n $token ]]; then
  runs_json=''
  if runs_json=$(curl --fail --silent --show-error --connect-timeout 10 --max-time 20 \
    --header 'Accept: application/vnd.github+json' \
    --header "Authorization: Bearer $token" \
    --header 'X-GitHub-Api-Version: 2022-11-28' \
    --get "$api/repos/$repository/actions/workflows/ci.yml/runs" \
    --data-urlencode "branch=$branch" \
    --data-urlencode "head_sha=$sha" \
    --data-urlencode 'event=workflow_dispatch' \
    --data-urlencode 'per_page=100' 2>/dev/null); then
    run_json=$(jq -cer --arg sha "$sha" --arg branch "$branch" '
      (.workflow_runs // []) as $runs
      | select((.total_count // -1) == ($runs | length))
      | select(all($runs[]; .head_sha == $sha and .head_branch == $branch and .event == "workflow_dispatch"))
      | $runs | sort_by(.created_at) | last
      | select(.status == "completed" and .conclusion == "success")
    ' <<<"$runs_json" 2>/dev/null) || run_json=''
    run_id=$(jq -r '.id // empty' <<<"${run_json:-null}" 2>/dev/null || true)
    if [[ $run_id =~ ^[0-9]+$ ]]; then
      jobs_json=''
      if jobs_json=$(curl --fail --silent --show-error --connect-timeout 10 --max-time 20 \
        --header 'Accept: application/vnd.github+json' \
        --header "Authorization: Bearer $token" \
        --header 'X-GitHub-Api-Version: 2022-11-28' \
        "$api/repos/$repository/actions/runs/$run_id/jobs?filter=latest&per_page=100" 2>/dev/null) &&
        jq -e '
          . as $response
          | ($response.jobs // []) as $jobs
          | ($jobs | map(.name) | sort) as $names
          | ($response.total_count == ($jobs | length))
            and ($names == ["Bash 4.2 minimum", "Bash 5.3 bindings", "Pinned ShellCheck", "test (macos-latest)", "test (ubuntu-24.04)"]
                 or $names == ["Bash 4.2 minimum", "Bash 5.3 bindings", "Pinned ShellCheck", "Verify reusable CI on main promotion", "test (macos-latest)", "test (ubuntu-24.04)"])
            and all($jobs[]; .status == "completed" and
              ((.name == "Verify reusable CI on main promotion" and .conclusion == "skipped") or
               (.name != "Verify reusable CI on main promotion" and .conclusion == "success")))
        ' <<<"$jobs_json" >/dev/null 2>&1; then
        reusable=true
      fi
    fi
  fi
fi

printf 'reusable=%s\n' "$reusable" >>"$GITHUB_OUTPUT"
