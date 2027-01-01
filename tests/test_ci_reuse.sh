#!/usr/bin/env bash
# shellcheck source=tests/lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

reuse_script=$repo_dir/.github/scripts/reuse-ci-on-main.sh
reuse_tmp=$(mktemp -d "${TMPDIR:-/tmp}/lmline-ci-reuse.XXXXXX") || fail 'could not create CI reuse fixtures'
trap 'rm -rf "$reuse_tmp"' EXIT
fake_bin=$reuse_tmp/bin
mkdir -p "$fake_bin"
export RUNS_FIXTURE=$reuse_tmp/runs.json JOBS_FIXTURE=$reuse_tmp/jobs.json
export CURL_CALLS=$reuse_tmp/calls GITHUB_OUTPUT=$reuse_tmp/output
cat >"$fake_bin/curl" <<'CURL'
#!/usr/bin/env bash
set -eu
endpoint=''
for arg in "$@"; do
  case "$arg" in
    */actions/workflows/ci.yml/runs) endpoint=runs ;;
    */actions/runs/*/jobs\?filter=latest\&per_page=100) endpoint=jobs ;;
  esac
done
case "${FAKE_CURL_FAIL:-}" in
  "$endpoint") exit 22 ;;
esac
case "$endpoint" in
  runs)
    for expected in "branch=$CI_VERIFICATION_BRANCH" "head_sha=$GITHUB_SHA" "event=workflow_dispatch" 'per_page=100'; do
      found=0
      for arg in "$@"; do [[ $arg == "$expected" ]] && found=1; done
      (( found )) || exit 2
    done
    printf 'runs\n' >>"$CURL_CALLS"
    cat "$RUNS_FIXTURE"
    ;;
  jobs)
    found=0
    for arg in "$@"; do [[ $arg == *'/actions/runs/42/jobs?filter=latest&per_page=100' ]] && found=1; done
    (( found )) || exit 2
    printf 'jobs\n' >>"$CURL_CALLS"
    cat "$JOBS_FIXTURE"
    ;;
  *) exit 2 ;;
esac
CURL
chmod +x "$fake_bin/curl"
PATH="$fake_bin:$PATH"
export PATH
export GITHUB_API_URL=https://api.example.test GITHUB_REPOSITORY=owner/repo
export GITHUB_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
export GITHUB_TOKEN=fixture-token CI_VERIFICATION_BRANCH=mizu

write_run() {
  local sha=${1:-$GITHUB_SHA} branch=${2:-mizu} event=${3:-workflow_dispatch}
  local status=${4:-completed} conclusion=${5:-success} total=${6:-1}
  jq -n --arg sha "$sha" --arg branch "$branch" --arg event "$event" \
    --arg status "$status" --arg conclusion "$conclusion" --argjson total "$total" \
    '{total_count:$total,workflow_runs:[{id:42,head_sha:$sha,head_branch:$branch,event:$event,status:$status,conclusion:$conclusion,created_at:"2026-12-28T00:00:00Z"}]}' >"$RUNS_FIXTURE"
}

write_jobs() {
  local failed=${1:-} gate=${2:-0} extra=${3:-0} missing=${4:-} total
  local jobs='[{"name":"Bash 4.2 minimum","status":"completed","conclusion":"success"},{"name":"Bash 5.3 bindings","status":"completed","conclusion":"success"},{"name":"Pinned ShellCheck","status":"completed","conclusion":"success"},{"name":"test (macos-latest)","status":"completed","conclusion":"success"},{"name":"test (ubuntu-24.04)","status":"completed","conclusion":"success"}]'
  if [[ -n $failed ]]; then
    jobs=$(jq -c --arg name "$failed" 'map(if .name == $name then .conclusion="failure" else . end)' <<<"$jobs")
  fi
  if [[ -n $missing ]]; then
    jobs=$(jq -c --arg name "$missing" 'map(select(.name != $name))' <<<"$jobs")
  fi
  if (( gate )); then
    jobs=$(jq -c '. + [{"name":"Verify reusable CI on main promotion","status":"completed","conclusion":"skipped"}]' <<<"$jobs")
  fi
  if (( extra )); then
    jobs=$(jq -c '. + [{"name":"unexpected job","status":"completed","conclusion":"success"}]' <<<"$jobs")
  fi
  total=$(jq 'length' <<<"$jobs")
  jq -n --argjson total "$total" --argjson jobs "$jobs" '{total_count:$total,jobs:$jobs}' >"$JOBS_FIXTURE"
}

expect_reuse() {
  local expected=$1 fail_at=${2:-}
  : >"$GITHUB_OUTPUT"
  : >"$CURL_CALLS"
  FAKE_CURL_FAIL=$fail_at "$reuse_script" || fail "CI reuse probe failed for expected=$expected"
  [[ $(<"$GITHUB_OUTPUT") == "reusable=$expected" ]] || fail "CI reuse expected $expected, got $(<"$GITHUB_OUTPUT")"
}

write_run
write_jobs
expect_reuse true
[[ $(<"$CURL_CALLS") == $'runs\njobs' ]] || fail 'exact green run was not checked through its jobs'

write_jobs '' 1
expect_reuse true

write_run bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
write_jobs
expect_reuse false
[[ $(<"$CURL_CALLS") == runs ]] || fail 'mismatched SHA reached job reuse'

write_run "$GITHUB_SHA" main
expect_reuse false
write_run "$GITHUB_SHA" mizu push
expect_reuse false
write_run "$GITHUB_SHA" mizu workflow_dispatch in_progress success
expect_reuse false
write_run
write_jobs 'Pinned ShellCheck'
expect_reuse false
write_jobs '' 0 0 'Pinned ShellCheck'
expect_reuse false
write_jobs 'Bash 5.3 bindings'
expect_reuse false
write_jobs '' 0 0 'Bash 5.3 bindings'
expect_reuse false
write_jobs '' 0 1
expect_reuse false
write_jobs
jq '.total_count = 6' "$JOBS_FIXTURE" >"$reuse_tmp/jobs.incomplete.json"
mv "$reuse_tmp/jobs.incomplete.json" "$JOBS_FIXTURE"
expect_reuse false
write_jobs
write_run "$GITHUB_SHA" mizu workflow_dispatch completed success 2
expect_reuse false
jq -n --arg sha "$GITHUB_SHA" '{total_count:2,workflow_runs:[{id:42,head_sha:$sha,head_branch:"mizu",event:"workflow_dispatch",status:"completed",conclusion:"success",created_at:"2026-12-28T00:00:00Z"},{id:43,head_sha:$sha,head_branch:"mizu",event:"workflow_dispatch",status:"completed",conclusion:"failure",created_at:"2026-12-28T00:01:00Z"}]}' >"$RUNS_FIXTURE"
expect_reuse false
write_run
expect_reuse false runs

ok 'main CI reuse requires exact SHA and the complete successful CI job set'
