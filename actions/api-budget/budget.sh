#!/usr/bin/env bash
# Measure a job's GitHub API budgets, and collect the rate-limit errors its gh
# calls meet, as OTLP log lines.
#
#   budget.sh start               remember the budgets now, and put bin/gh first on PATH
#   budget.sh end                 send one line per resource, and the errors noted
#   budget.sh seen FILE ARGS...   bin/gh only: `gh ARGS...` failed with the error text in FILE
#
# NEVER FAILS THE JOB, and never holds it: the calls are made side by side and the
# lines go out in one request, each limited to 3 seconds. Without a key and an endpoint
# nothing is read, written or put on PATH.
#
# What GitHub counts:
#   - A token can have more than one hourly counter. GET /rate_limit reports one, and
#     calls to a repository can be charged to another, with its own reset, that only
#     their own headers show. That is the one a workflow spends, so both are read.
#   - A read costs one REST call and one GraphQL point, and may count towards the
#     secondary (burst) limit. Hence one read per step and no polling.
#   - The secondary limit has no status endpoint. It shows only as a 403 or a 429,
#     which is why errors are noted where they happen.
#
# What is sent is the fields in lines.jq and `record`, nothing else. A path is cut
# down to the words GitHub itself uses (template), because a branch, a label or a file
# name can say who a customer is.
#
# Errors wait in a file under RUNNER_TEMP until `end`. So no script needs the
# ingestion key, a failing call is not made slower, and a job that is killed before
# its last step loses them.
#
# Reads GH_TOKEN (the job's GITHUB_TOKEN), APP_TOKEN, OTLP_URL, OTLP_KEY and the
# runner's GITHUB_* variables. bash 3.2 (macOS). curl and jq, not gh: the base runner
# image has no gh. test.sh runs it against a local receiver.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE="${RUNNER_TEMP:-/nonexistent}/api-budget"
ERRORS="$STATE/errors.jsonl"
MAX_ERRORS=50     # a script that loops over a spent budget must not grow the request

say() { echo "api-budget: $*"; }

# A name for a token that is not the token. It stays in RUNNER_TEMP and is never sent.
token_id() { printf '%s' "$1" | cksum; }

# identity_of TOKEN: whose budget it spends. A job mints several App tokens and they
# share one budget, so any installation token that is not the job's own is the App.
identity_of() {
  if [ -z "$1" ]; then echo unknown
  elif [ "$(token_id "$1")" = "$(cat "$STATE/github-token.id" 2>/dev/null)" ]; then echo github-token
  else case "$1" in ghs_*) echo app ;; *) echo person ;; esac; fi
}

# template PATH: a REST path as a pattern. The query goes, and any segment that is
# not one of GitHub's own words becomes {}. An unknown word is hidden, so a new
# endpoint loses detail and never leaks a name.
WORDS=' actions annotations artifacts assignees attempts blocked_by branches check-runs check-suites collaborators comments commits compare contents dependencies deployments events files git graphql installation issue-fields issue-types issues jobs labels logs members merge orgs permission properties protection pulls rate_limit ref refs releases repos requested_reviewers rerun rerun-failed-jobs reviews rulesets runners runs search secrets status statuses tags teams timeline trees user users values variables workflows '
template() {
  local path="${1%%[?#]*}" out='' seg named=0
  path="${path#http*://*/}"
  local IFS=/
  set -f
  # shellcheck disable=SC2086  # split on / on purpose, with globbing off
  set -- ${path#/}
  set +f
  # A name can be one of GitHub's words, so these go by position.
  case "${1:-}" in
    repos) out='/repos/{owner}/{repo}'; named=3 ;;
    orgs)  out='/orgs/{org}';           named=2 ;;
    users) out='/users/{user}';         named=2 ;;
  esac
  shift $(( named < $# ? named : $# ))
  for seg in "$@"; do
    case "$seg" in
      '') ;;
      # What follows is a name or a path of any depth, whatever it looks like.
      contents|ref|refs|compare|branches|labels) out="$out/$seg/{}"; break ;;
      *) case "$WORDS" in *" $seg "*) out="$out/$seg" ;; *) out="$out/{}" ;; esac ;;
    esac
  done
  echo "${out:-/}"
}

# endpoint_of GH-ARGS...: the endpoint a gh command line asks for. `gh api` names
# it; any other is its first two words, where the second is always a subcommand and
# never a name.
endpoint_of() {
  if [ "${1:-}" != api ]; then
    [[ "${1:-} ${2:-}" =~ ^(cache|issue|label|pr|release|repo|run|secret|variable|workflow)\ [a-z-]+$ ]] &&
      echo "gh $1 $2" || echo gh
    return
  fi
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      -X|--method|-H|--header|-f|--raw-field|-F|--field|-q|--jq|-t|--template|--input|--cache|--hostname|-p|--preview)
        [ $# -ge 2 ] || break; shift 2 ;;
      -*) shift ;;
      *)  template "$1"; return ;;
    esac
  done
  echo /
}

# header NAME FILE: one header of the last response in a file curl's -D wrote.
header() {
  awk -v want="$1" '/^HTTP\// { v = "" }
    { sub(/\r$/, ""); i = index($0, ":")
      if (i && tolower(substr($0, 1, i - 1)) == want) { v = substr($0, i + 1); sub(/^[ \t]+/, "", v) } }
    END { print v }' "$2" 2>/dev/null
}

# record STATUS ENDPOINT IDENTITY TEXT-FILE [HEADERS-FILE]
# primary: the hourly budget is spent. secondary: too fast, whatever is left of it.
record() {
  local status="$1" endpoint="$2" identity="$3" text="$4" heads="${5:-}"
  local kind='' left='' wait='' reset='' resource=''
  if [ -n "$heads" ]; then
    left="$(header x-ratelimit-remaining "$heads")"
    wait="$(header retry-after "$heads")"
    reset="$(header x-ratelimit-reset "$heads")"
    resource="$(header x-ratelimit-resource "$heads")"
  fi
  if   grep -qiE 'secondary rate limit|abuse detection' "$text" 2>/dev/null; then kind=secondary
  elif grep -qiE 'API rate limit (already )?exceeded' "$text" 2>/dev/null; then kind=primary
  else
    case "$status" in
      403|429) if   [ "$left" = 0 ];     then kind=primary
               elif [ -n "$wait" ];      then kind=secondary
               elif [ "$status" = 429 ]; then kind="${left:+secondary}"; kind="${kind:-unknown}"
               fi ;;
    esac
  fi
  [ -n "$kind" ] || return 0     # a 403 for a missing permission, a 404, a network error
  # Digits only: a proxy could answer anything.
  [[ "$wait"   =~ ^[0-9]{1,6}$ ]]  || wait=''
  [[ "$reset"  =~ ^[0-9]{1,12}$ ]] || reset=''
  [[ "$status" =~ ^[0-9]{3}$ ]]    || status=''
  [[ "$resource" =~ ^[a-z_]{1,40}$ ]] || resource=''
  if [ -z "$wait" ] && [ "$kind" = primary ] && [ -n "$reset" ]; then
    wait=$(( reset - $(date +%s) )); [ "$wait" -ge 0 ] || wait=0
  fi
  jq -nc --arg t "$(date +%s)" --arg k "$kind" --arg s "$status" --arg w "$wait" \
     --arg e "$endpoint" --arg i "$identity" --arg r "$resource" \
     '{at: $t, limit_kind: $k, status: ($s | tonumber? // null), retry_after_s: ($w | tonumber? // null),
       endpoint: $e, identity: $i, resource: $r}' >> "$ERRORS" 2>/dev/null
  return 0
}

# seen FILE ARGS...: a failed gh call whose error text looks like a rate limit.
seen() {
  local text="$1" status
  shift
  if [ -f "$ERRORS" ] && [ "$(wc -l < "$ERRORS")" -ge "$MAX_ERRORS" ]; then return 0; fi
  # `gh api` ends in "(HTTP 403)", the other commands say "HTTP 403: message (url)".
  status="$(sed -nE 's/^(.*[^[:alnum:]])?HTTP ([0-9]{3})([^0-9].*)?$/\2/p' "$text" | sed -n 1p)"
  record "$status" "$(endpoint_of "$@")" "$(identity_of "${GH_TOKEN:-${GITHUB_TOKEN:-}}")" "$text"
}

# ask OUT IDENTITY TOKEN ENDPOINT URL [CURL-ARGS...]: one call, its body in OUT.body and
# its headers in OUT.head, with a rate-limit error noted. Fails unless GitHub answered 200.
# The token goes to curl on stdin, so it never shows in a process list.
ask() {
  local out="$1" identity="$2" token="$3" endpoint="$4" code
  shift 4
  code="$(printf 'header = "Authorization: Bearer %s"\n' "$token" \
    | curl -q -sS --connect-timeout 2 --max-time 3 -K - -H 'Accept: application/vnd.github+json' \
        -D "$out.head" -o "$out.body" -w '%{http_code}' "$@" 2>/dev/null)"
  # GraphQL says a spent budget with a 200. A repository's own text is not searched for one.
  if [ "$code" != 200 ] || [ "$endpoint" = /graphql ]; then record "$code" "$endpoint" "$identity" "$out.body" "$out.head"; fi
  [ "$code" = 200 ]
}

# counter FILE: the budget in the headers of the call that wrote FILE, or null.
counter() {
  local name v pairs=()
  for name in limit used remaining reset; do
    v="$(header "x-ratelimit-$name" "$1")"
    [[ "$v" =~ ^[0-9]{1,12}$ ]] || { echo null; return; }
    pairs+=("\"$name\":$((10#$v))")
  done
  (IFS=,; echo "{${pairs[*]}}")
}

# read_budget OUT IDENTITY TOKEN: {IDENTITY: {repo: {core, graphql}, org: {core, graphql, search}}}
# in OUT. `repo` is what calls to a repository spend, read from the headers of two of them;
# `org` is what GET /rate_limit reports. No OUT when GitHub gave neither.
read_budget() {
  local out="$1" identity="$2" token="$3" api="${GITHUB_API_URL:-https://api.github.com}" repo="${GITHUB_REPOSITORY:-}" query org=null
  # shellcheck disable=SC2016  # GraphQL variables, not the shell's
  query="$(jq -nc --arg o "${repo%%/*}" --arg n "${repo#*/}" \
    '{query: "query($o: String!, $n: String!) { repository(owner: $o, name: $n) { id } }", variables: {o: $o, n: $n}}')"
  ask "$out.core" "$identity" "$token" '/repos/{owner}/{repo}' "$api/repos/$repo" &
  ask "$out.graphql" "$identity" "$token" /graphql "${GITHUB_GRAPHQL_URL:-$api/graphql}" --data-binary "$query" &
  if ask "$out.org" "$identity" "$token" /rate_limit "$api/rate_limit"; then
    org="$(jq -c '.resources | select(type == "object") | {core, graphql, search}' "$out.org.body" 2>/dev/null)"
  fi
  wait
  jq -nc -e --arg i "$identity" --argjson c "$(counter "$out.core.head")" --argjson g "$(counter "$out.graphql.head")" \
     --argjson org "${org:-null}" 'def known: with_entries(select(.value != null)) | select(length > 0);
       {repo: ([{core: $c, graphql: $g} | known] | first), org: ([$org // {} | known] | first)}
       | known | {($i): .}' > "$out" 2>/dev/null \
    || { rm -f "$out"; say "could not read the budget of $identity"; }
  rm -f "$out".{core,graphql,org}.{head,body}
}

# read_budgets WHEN: every identity's budget, in WHEN.IDENTITY.json
read_budgets() {
  read_budget "$STATE/$1.github-token.json" github-token "$GH_TOKEN" &
  if [ -n "${APP_TOKEN:-}" ]; then read_budget "$STATE/$1.app.json" app "$APP_TOKEN" & fi
  wait
}

# budgets WHEN: what read_budgets kept, as one object.
budgets() { cat "$STATE/$1".*.json 2>/dev/null | jq -sc 'add // {}'; }

# ready: is this turned on? Prints why not.
ready() {
  if [ -z "${OTLP_KEY:-}" ] || [ -z "${OTLP_URL:-}" ]; then say "off: no ingestion key or endpoint"; return 1; fi
  if [ -z "${GH_TOKEN:-}" ] || [ -z "${RUNNER_TEMP:-}" ]; then say "skipped: no token or no RUNNER_TEMP"; return 1; fi
  # The key goes to this address, so nothing but https, or this machine for tests.
  if ! [[ "$OTLP_URL" =~ ^(https://[A-Za-z0-9.-]+|http://127\.0\.0\.1)(:[0-9]+)?(/[A-Za-z0-9._/-]*)?$ ]]; then
    say "skipped: the endpoint is not a plain https URL"; return 1
  fi
  if ! [[ "$OTLP_KEY" =~ ^[A-Za-z0-9._~+/=-]+$ ]]; then
    say "skipped: the key holds a character no header may"; return 1
  fi
  if ! command -v jq >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then say "skipped: jq or curl missing"; return 1; fi
  (umask 077; mkdir -p "$STATE") 2>/dev/null || { say "skipped: RUNNER_TEMP is not writable"; return 1; }
}

start() {
  token_id "$GH_TOKEN" > "$STATE/github-token.id"
  read_budgets start
  if [ -n "${GITHUB_PATH:-}" ] && command -v gh >/dev/null 2>&1; then echo "$HERE/bin" >> "$GITHUB_PATH"; fi
}

end() {
  local req="$STATE/request.json" code
  read_budgets end
  : >> "$ERRORS"
  jq -nc -f "$HERE/lines.jq" --argjson before "$(budgets start)" --argjson after "$(budgets end)" \
    --slurpfile errors "$ERRORS" --arg now "$(date +%s)" --arg repo "${GITHUB_REPOSITORY:-}" \
    --arg workflow "${GITHUB_WORKFLOW:-}" --arg job "${GITHUB_JOB:-}" \
    --arg run "${GITHUB_RUN_ID:-}" --arg attempt "${GITHUB_RUN_ATTEMPT:-}" > "$req" 2>/dev/null
  rm -f "$ERRORS"
  if [ ! -s "$req" ]; then say "nothing to send"; return; fi
  # No -L: a redirect must not carry the key somewhere else.
  code="$(printf 'header = "signoz-ingestion-key: %s"\n' "$OTLP_KEY" \
    | curl -q -sS --connect-timeout 2 --max-time 3 -K - -H 'Content-Type: application/json' \
        --data-binary "@$req" -o /dev/null -w '%{http_code}' "${OTLP_URL%/}/v1/logs" 2>/dev/null)"
  rm -f "$req"
  case "$code" in
    2??) say "sent" ;;
    *)   say "not sent: the receiver answered ${code:-nothing}" ;;
  esac
}

cmd="${1:-}"; [ $# -eq 0 ] || shift
case "$cmd" in
  start) if ready; then start; fi ;;
  end)   if ready; then end; fi ;;
  seen)  seen "$@" ;;
  *)     say "unknown command '$cmd'; nothing done" ;;
esac
exit 0
