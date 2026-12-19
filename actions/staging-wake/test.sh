#!/usr/bin/env bash
# Assert what staging-wake.sh promises, with a fake curl first on PATH: wake
# returns at once by default and polls to awake with `wait`; a refusal fails the
# step and prints the control plane's answer; the guard deploys when staging is
# awake or the control plane is down, and records the commit (and does not
# deploy) when it sleeps. No token reaches curl's command line.
# The checks are single-quoted on purpose: check evaluates them after the run.
# shellcheck disable=SC2016
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/staging-wake.sh"
W="$(mktemp -d "${TMPDIR:-/tmp}/staging-wake-test.XXXXXX")"
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin"
pass=0; fail=0

# The fake curl logs "METHOD path bearer body" to $W/log and its arguments to
# $W/argv. It answers from the environment:
#   WAKE_CODE     the wake's HTTP status (200 answers waking, else an error)
#   $W/phases     one phase per /status call, the last one repeated
#   STATUS_CODE   /status's HTTP status (default 200)
#   PENDING_CODE  /deploy-pending's HTTP status (default 200)
#   CURL_DOWN     set: nothing answers
cat > "$W/bin/curl" <<'STUB'
#!/usr/bin/env bash
cfg=$(cat)
printf '%s\n' "$*" >> "$W/argv"
out="" method=GET data="" url="${*: -1}"
while [ $# -gt 0 ]; do
  case "$1" in -o) out=$2; shift ;; -X) method=$2; shift ;; --data) data=$2; shift ;; esac
  shift
done
reply() { if [ -n "$out" ]; then printf '%s' "$2" > "$out"; printf '%s' "$1"; else printf '%s' "$2"; fi; }
case "$url" in
  *audience=*) printf '{"value":"oidc.token.x"}'; exit 0 ;;
esac
if [ -n "${CURL_DOWN:-}" ]; then printf '000'; exit 7; fi
printf '%s %s %s %s\n' "$method" "${url#http://hub.test}" "$(sed -n 's/.*Bearer \(.*\)"$/\1/p' <<<"$cfg")" "$data" >> "$W/log"
case "$url" in
  */wake)
    if [ "${WAKE_CODE:-200}" = 200 ]; then reply 200 '{"phase":"waking","until":"2030-01-01T02:00:00.000Z"}'
    else reply "$WAKE_CODE" '{"error":"forbidden"}'; fi ;;
  */status)
    phase=$(head -n 1 "$W/phases")
    if [ "$(wc -l < "$W/phases")" -gt 1 ]; then tail -n +2 "$W/phases" > "$W/phases.next"; mv "$W/phases.next" "$W/phases"; fi
    reply "${STATUS_CODE:-200}" "{\"phase\":\"$phase\",\"since\":\"2030-01-01T00:00:00.000Z\",\"until\":null}" ;;
  */deploy-pending) reply "${PENDING_CODE:-200}" '{"recorded":true}' ;;
  *) reply 404 '{"error":"not-found"}' ;;
esac
STUB
chmod +x "$W/bin/curl"

# run MODE PHASES [VAR=value ...]: runs the script; stdout+stderr in $W/out, outputs in $W/gh.
run() {
  local mode="$1" phases="$2"; shift 2
  : > "$W/log"; : > "$W/argv"; : > "$W/gh"
  tr ',' '\n' <<<"$phases" > "$W/phases"
  env -i PATH="$W/bin:$PATH" W="$W" TMPDIR="$W" GITHUB_OUTPUT="$W/gh" \
    PRODUCT=demo HUB_URL=http://hub.test/ AUDIENCE=example-audience \
    HOURS=2 WAIT=false MAX_WAIT_MINUTES=12 POLL_SECONDS=0 \
    ACTIONS_ID_TOKEN_REQUEST_URL='http://token.test/?x=1' ACTIONS_ID_TOKEN_REQUEST_TOKEN=request.token.y \
    GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 GITHUB_REF_NAME=develop \
    GITHUB_WORKFLOW_REF=example-org/example-repo/.github/workflows/deploy-staging.yml@refs/heads/develop \
    "$@" bash "$SCRIPT" "$mode" > "$W/out" 2>&1
}
out_of() { sed -n "s/^$1=//p" "$W/gh" | tail -n 1; }
count() { grep -c -- "$1" "$W/log"; }
# check NAME COMMAND...: passes when the command succeeds, else prints the run's output.
check() {
  local name="$1"; shift
  if "$@"; then printf '  ok   %s\n' "$name"; pass=$((pass + 1))
  else printf '  FAIL %s\n%s\n' "$name" "$(cat "$W/out" "$W/log")"; fail=$((fail + 1)); fi
}
is() { [ "$1" = "$2" ]; }
has() { grep -qF -- "$2" "$W/$1"; }

echo "wake"
run wake waking,waking,awake
check "without wait it returns waking at once and never polls" \
  eval 'is "$(out_of phase)" waking && is "$(count /status)" 0'
check "it sends the OIDC token and the hours" has log 'POST /api/staging/demo/wake oidc.token.x {"hours":2}'
check "no token reaches curl's command line" eval '! grep -q "oidc.token.x\|request.token.y" "$W/argv"'

run wake waking,waking,awake WAIT=true HOURS=8
check "with wait it polls until awake and keeps the wake's until" \
  eval 'is "$(out_of phase)" awake && is "$(count /status)" 3 && is "$(out_of until)" 2030-01-01T02:00:00.000Z'

run wake waking WAIT=true MAX_WAIT_MINUTES=0
check "with wait it fails at the timeout" eval '! is "$(out_of phase)" "" && has out "::error::staging of demo was not awake after 0 minutes"'

run wake waking,failed WAIT=true
check "with wait it fails when staging fails to wake" has out '::error::staging of demo failed to wake'

run wake awake WAKE_CODE=403
check "a 403 fails the step and prints the control plane's answer" has out 'HTTP 403 to the wake: {"error":"forbidden"}'

run wake awake ACTIONS_ID_TOKEN_REQUEST_URL=
check "without id-token: write it fails and says so" eval 'has out "id-token: write" && is "$(count wake)" 0'

run wake awake PRODUCT='../x'
check "a product that is not an id is refused before any request" eval 'has out "product must be a product id" && is "$(count wake)" 0'

run wake awake HOURS=lots
check "hours that are not a number are refused" has out '::error::hours must be a number'

echo "guard"
run guard awake
check "awake: deploy, nothing recorded" eval 'is "$(out_of deploy)" true && is "$(count deploy-pending)" 0'

for phase in asleep waking sleeping; do
  run guard "$phase"
  check "$phase: the deploy is recorded once and skipped" \
    eval 'is "$(out_of deploy)" false && is "$(count deploy-pending)" 1 && has out "::notice::Staging is asleep"'
done
check "it records the commit, the caller's workflow file and the branch" has log \
  'POST /api/staging/demo/deploy-pending oidc.token.x {"sha":"0123456789abcdef0123456789abcdef01234567","workflow":"deploy-staging.yml","ref":"develop"}'

run guard asleep PENDING_CODE=500
check "a failed record warns and deploys" \
  eval 'is "$(out_of deploy)" true && has out "::warning::staging is asleep but recording the deploy failed"'

run guard awake STATUS_CODE=503
check "a 503 (control off) warns and deploys" \
  eval 'is "$(out_of deploy)" true && has out "::warning::could not ask whether staging is awake (HTTP 503)"'

run guard awake CURL_DOWN=1
check "a control plane that is down warns and deploys" \
  eval 'is "$(out_of deploy)" true && has out "::warning::could not ask whether staging is awake (HTTP 000)"'

run guard awake HUB_URL=
check "without the control plane's URL it warns and deploys" \
  eval 'is "$(out_of deploy)" true && has out "::warning::cannot ask whether staging is awake: hub-url"'

run guard awake ACTIONS_ID_TOKEN_REQUEST_URL=
check "without an OIDC token it warns and deploys" \
  eval 'is "$(out_of deploy)" true && has out "id-token: write" && ! has out "::error::"'

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
