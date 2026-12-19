#!/usr/bin/env bash
# staging-wake.sh wake|guard. Wake a product's on-demand staging through the
# control plane, or decide whether a deploy runs now or when a sleeping staging
# wakes. action.yml lists the inputs; they arrive in the environment.
set -euo pipefail

mode="${1:-}"
PRODUCT="${PRODUCT:-}"
HUB_URL="${HUB_URL:-}"
HUB_URL="${HUB_URL%/}"
AUDIENCE="${AUDIENCE:-}"
OUT="${GITHUB_OUTPUT:-/dev/null}"
base="$HUB_URL/api/staging/$PRODUCT"
NO_TOKEN="no OIDC token: the job needs permissions: id-token: write"

# What is wrong with the inputs, or nothing.
input_problem() {
  if ! [[ $PRODUCT =~ ^[A-Za-z0-9_-]{1,64}$ ]]; then echo "product must be a product id, got: '$PRODUCT'"
  elif [[ ! $HUB_URL =~ ^https?:// ]]; then echo "hub-url is empty or not a URL (pass the organisation variable that names the control plane)"
  elif ! [[ $AUDIENCE =~ ^[A-Za-z0-9._:/-]+$ ]]; then echo "audience is empty or not an audience (pass the organisation variable that holds it)"
  fi
}

# curl with a bearer token on stdin, so the token never shows in a process list.
authed() {
  local t="$1"; shift
  printf 'header = "Authorization: Bearer %s"\n' "$t" \
    | curl -sS --connect-timeout 5 --max-time 20 -K - "$@"
}

# A fresh OIDC token for the audience; fails when the job cannot get one.
oidc_token() {
  [ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || return 1
  local t
  t=$(authed "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" -f "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=$AUDIENCE" \
    | jq -r '.value // empty') || true
  [ -n "$t" ] || return 1
  echo "::add-mask::$t" >&2
  printf '%s' "$t"
}

body_file=$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/staging-wake.XXXXXX")
trap 'rm -f "$body_file"' EXIT
token="" phase="" until="" deploy=""

# call METHOD PATH [JSON]: prints the HTTP status ("000" when nothing answered); the body lands in $body_file.
call() {
  local args=(-o "$body_file" -w '%{http_code}' -X "$1" -H 'Accept: application/json') status
  [ -z "${3:-}" ] || args+=(-H 'Content-Type: application/json' --data "$3")
  : > "$body_file"
  status=$(authed "$token" "${args[@]}" "$base$2" 2>/dev/null) || true
  printf '%s' "${status:-000}"
}

# The phase, and the hold's end when the answer names one (a poll keeps the wake's).
read_answer() {
  local u
  phase=$(jq -r '.phase // empty' "$body_file" 2>/dev/null) || phase=""
  u=$(jq -r '.until // empty' "$body_file" 2>/dev/null) || u=""
  [ -z "$u" ] || until=$u
}

outputs() {
  printf 'phase=%s\nuntil=%s\n' "$phase" "$until" >> "$OUT"
  [ -z "$deploy" ] || printf 'deploy=%s\n' "$deploy" >> "$OUT"
}

die() { outputs; echo "::error::$1"; exit 1; }

wake() {
  local problem status
  problem=$(input_problem)
  [ -z "$problem" ] || die "$problem"
  [[ ${HOURS:-} =~ ^(0|[1-9][0-9]*)([.][0-9]+)?$ ]] || die "hours must be a number, got: ${HOURS:-}"
  [[ ${MAX_WAIT_MINUTES:-} =~ ^[0-9]+$ ]] || die "max-wait-minutes must be a whole number, got: ${MAX_WAIT_MINUTES:-}"
  token=$(oidc_token) || die "$NO_TOKEN"
  status=$(call POST /wake "$(jq -nc --argjson hours "$HOURS" '{$hours}')")
  [ "$status" = 200 ] || die "the control plane answered HTTP $status to the wake: $(cat "$body_file")"
  read_answer
  echo "Staging of $PRODUCT is $phase, held until ${until:-?}."

  if [ "${WAIT:-}" = true ]; then
    local deadline=$(( $(date +%s) + MAX_WAIT_MINUTES * 60 ))
    while [ "$phase" != awake ]; do
      [ "$phase" != failed ] || die "staging of $PRODUCT failed to wake"
      [ "$(date +%s)" -lt "$deadline" ] || die "staging of $PRODUCT was not awake after $MAX_WAIT_MINUTES minutes (last phase: $phase)"
      sleep "${POLL_SECONDS:-20}"
      # A fresh token each poll: a long wait outlives the first one.
      token=$(oidc_token) || die "$NO_TOKEN"
      status=$(call GET /status)
      if [ "$status" = 200 ]; then
        read_answer
        echo "  $phase"
      else
        echo "  the control plane answered HTTP $status; asking again"
      fi
    done
    echo "Staging of $PRODUCT is awake."
  fi
  outputs
}

# Never fails: anything but a recorded deploy for a sleeping staging deploys now.
guard() {
  local problem status workflow
  deploy=true
  problem=$(input_problem)
  if [ -n "$problem" ]; then
    echo "::warning::cannot ask whether staging is awake: $problem; deploying as usual"
    outputs; return
  fi
  if ! token=$(oidc_token); then
    echo "::warning::cannot ask whether staging is awake: $NO_TOKEN; deploying as usual"
    outputs; return
  fi
  status=$(call GET /status)
  [ "$status" != 200 ] || read_answer
  case "$status:$phase" in
    200:asleep | 200:waking | 200:sleeping)
      # The caller's own workflow file: the control plane dispatches it on this branch.
      workflow="${GITHUB_WORKFLOW_REF:-}"
      workflow="${workflow%%@*}"
      workflow="${workflow##*/}"
      status=$(call POST /deploy-pending "$(jq -nc --arg sha "${GITHUB_SHA:-}" \
        --arg workflow "$workflow" --arg ref "${GITHUB_REF_NAME:-}" '{$sha, $workflow, $ref}')")
      if [ "$status" = 200 ]; then
        echo "::notice::Staging is asleep; the deploy of ${GITHUB_SHA:-} runs when it wakes."
        deploy=false
      else
        echo "::warning::staging is $phase but recording the deploy failed (HTTP $status: $(cat "$body_file")); deploying as usual"
      fi
      ;;
    200:*) echo "Staging of $PRODUCT is ${phase:-unknown}; deploying." ;;
    *) echo "::warning::could not ask whether staging is awake (HTTP $status); deploying as usual" ;;
  esac
  outputs
}

case "$mode" in
  wake) wake ;;
  guard) guard ;;
  *) echo "usage: staging-wake.sh wake|guard" >&2; exit 2 ;;
esac
