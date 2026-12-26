#!/usr/bin/env bash
# Run budget.sh against a local server that plays both GitHub and the OTLP receiver,
# and assert what arrives. The cases that matter most are the ones where something
# is missing or says no: the job must go on, nothing may leak, and it must be quick.
# BASH_BIN=/bin/bash runs budget.sh under the macOS bash 3.2.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASH_BIN="${BASH_BIN:-bash}"
T="$(mktemp -d "${TMPDIR:-/tmp}/api-budget.XXXXXX")"
pass=0; fail=0
ok()  { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want '$2', got '$3'"; fi; }

# --- One local server: GitHub answers from files, POST /v1/logs is kept ----------
# gh.* is GET /rate_limit. Calls to a repository answer with the same counter in their
# headers, or with the one in repo.core and repo.graphql ("used reset") when that exists.
cat > "$T/server.py" <<'PY'
import http.server, json, os, sys, time
D = sys.argv[1]
def read(name, default=''):
    try: return open(os.path.join(D, name)).read()
    except OSError: return default
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def answer(self, code, body=b'', headers=()):
        self.send_response(code)
        for k, v in headers: self.send_header(k, v)
        self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def repo(self, resource):
        try: c = json.loads(read('gh.body'))['resources'][resource]
        except (KeyError, ValueError): c = None
        own = read('repo.' + resource).split()
        if own: c = {'limit': 1000, 'used': int(own[0]), 'remaining': 1000 - int(own[0]), 'reset': int(own[1])}
        heads = [('X-RateLimit-' + k.title(), str(v)) for k, v in (c or {}).items()]
        self.answer(int(read('repo.code', '200')), read('repo.body', '{}').encode(), heads)
    def do_GET(self):
        with open(os.path.join(D, 'gets'), 'a') as f: f.write(self.path + ' ' + self.headers.get('Authorization', '') + '\n')
        if self.path == '/repos/acme/widgets': return self.repo('core')
        heads = [l.split(': ', 1) for l in read('gh.headers').splitlines() if l]
        self.answer(int(read('gh.code', '200')), read('gh.body').encode(), heads)
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        if self.path == '/graphql':
            with open(os.path.join(D, 'gets'), 'a') as f: f.write(self.path + ' ' + self.headers.get('Authorization', '') + ' ' + body.decode() + '\n')
            return self.repo('graphql')
        time.sleep(float(read('otlp.sleep', '0')))
        with open(os.path.join(D, 'posts'), 'ab') as f: f.write(body.strip() + b'\n')
        with open(os.path.join(D, 'keys'), 'a') as f: f.write('%s %s\n' % (self.path, self.headers.get('signoz-ingestion-key')))
        try: self.answer(int(read('otlp.code', '200')), b'{}')
        except OSError: pass
s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
open(os.path.join(D, 'port.tmp'), 'w').write(str(s.server_port)); os.rename(os.path.join(D, 'port.tmp'), os.path.join(D, 'port'))
s.serve_forever()
PY
mkdir -p "$T/srv" "$T/bin"
python3 "$T/server.py" "$T/srv" & SERVER=$!
trap 'kill "$SERVER" 2>/dev/null; rm -rf "$T"' EXIT
for _ in $(seq 100); do [ -s "$T/srv/port" ] && break; sleep 0.1; done
URL="http://127.0.0.1:$(cat "$T/srv/port")"

NOW=$(date +%s); RESET=$((NOW + 1800))
# budget CORE-USED [RESET] [GRAPHQL-USED] [GRAPHQL-RESET]
budget() {
  jq -n --argjson u "$1" --argjson r "${2:-$RESET}" --argjson g "${3:-0}" --argjson gr "${4:-$((NOW + 3600))}" \
    '{resources: {core: {limit: 1000, used: $u, remaining: (1000 - $u), reset: $r},
       graphql: {limit: 1000, used: $g, remaining: (1000 - $g), reset: $gr},
       search: {limit: 30, used: 0, remaining: 30, reset: $r}, scim: {limit: 15000, used: 0, remaining: 15000, reset: $r}},
      rate: {}}' > "$T/srv/gh.body"
}
fresh() {   # a new job: an empty RUNNER_TEMP, and a server that answers normally
  rm -rf "$T/job"; mkdir -p "$T/job"
  rm -f "$T/srv"/{gets,posts,keys,gh.code,gh.headers,otlp.code,otlp.sleep,repo.core,repo.graphql,repo.code,repo.body}
  export RUNNER_TEMP="$T/job" GITHUB_API_URL="$URL" GITHUB_GRAPHQL_URL="$URL/graphql" OTLP_URL="$URL" OTLP_KEY=key-for-tests GH_TOKEN=ghs_secret GITHUB_PATH="$T/path"
  : > "$T/path"
  export GITHUB_REPOSITORY=acme/widgets GITHUB_WORKFLOW=Dispatch GITHUB_JOB=dispatch GITHUB_RUN_ID=4242 GITHUB_RUN_ATTEMPT=2
  unset APP_TOKEN
}
run() { "$BASH_BIN" "$HERE/budget.sh" "$@"; }
count() { if [ -f "$T/srv/$1" ]; then wc -l < "$T/srv/$1" | tr -d ' '; else echo 0; fi; }
# field BODY RESOURCE-OR-KIND KEY: one attribute of the newest request's matching record
field() {
  tail -n 1 "$T/srv/posts" | jq -r --arg b "$1" --arg s "$2" --arg k "$3" '
    [.resourceLogs[].scopeLogs[].logRecords[] | select(.body.stringValue == $b)
     | (.attributes | map({key, value: (.value.intValue // .value.stringValue)}) | from_entries)
     | select(.resource == $s or .limit_kind == $s or "\(.identity) \(.resource)" == $s)] | first | .[$k] // "absent"'
}

echo "== a normal job =="
fresh; budget 100
run start > "$T/out"; eq "start exits 0" 0 $?
eq "start sends nothing" 0 "$(count posts)"
budget 137 "$RESET" 4 $((NOW + 3700))
run end >> "$T/out"; eq "end exits 0" 0 $?
eq "one request" 1 "$(count posts)"
eq "the path and the key" "/v1/logs key-for-tests" "$(cat "$T/srv/keys")"
eq "three calls per read" 6 "$(count gets)"
eq "the GraphQL one names the repository" '{"o":"acme","n":"widgets"}' "$(sed -n 's/^.graphql [^{]*//p' "$T/srv/gets" | head -n 1 | jq -c .variables)"
B=github.api_budget
eq "three lines, one per resource" 3 "$(jq '.resourceLogs[0].scopeLogs[0].logRecords | length' "$T/srv/posts")"
for kv in repository=acme/widgets workflow=Dispatch job=dispatch run_id=4242 run_attempt=2 identity=github-token counter=repo \
          limit=1000 used=137 remaining=863 "reset=$RESET" used_since_start=37 delta=estimate remaining_pct=86; do
  eq "core ${kv%%=*}" "${kv#*=}" "$(field $B core "${kv%%=*}")"
done
eq "unused at the start: the whole use counts" 4 "$(field $B graphql used_since_start)"
eq "an integer is a string in OTLP JSON" string "$(jq -r '.resourceLogs[0].scopeLogs[0].logRecords[0].attributes[] | select(.key == "limit") | .value.intValue | type' "$T/srv/posts")"
if grep -q 'ghs_secret\|key-for-tests' "$T/srv/posts" "$T/out"; then bad "a token or the key reached the request or the log"; else ok; fi

echo "== the App beside GITHUB_TOKEN =="
fresh; budget 100; export APP_TOKEN=ghs_app; run start >/dev/null; budget 110; run end >/dev/null
eq "one request for both" 1 "$(count posts)"
eq "three calls each per step" 12 "$(count gets)"
eq "each with its own token" 6 "$(grep -c 'Bearer ghs_app' "$T/srv/gets")"
eq "github-token" 10 "$(field $B 'github-token core' used_since_start)"
eq "app" 10 "$(field $B 'app core' used_since_start)"
fresh; budget 100; run start >/dev/null; budget 110; APP_TOKEN=ghs_app run end >/dev/null
eq "an App token only at the end has no start" no-start "$(field $B 'app core' delta)"
eq "and does not disturb the other" estimate "$(field $B 'github-token core' delta)"

echo "== repository calls have a counter of their own =="
# own CORE-USED GRAPHQL-USED: the counter in the headers of a repository call
own() { echo "$1 $((RESET + 900))" > "$T/srv/repo.core"; echo "$2 $((RESET + 900))" > "$T/srv/repo.graphql"; }
fresh; budget 100 "$RESET" 5 "$RESET"; own 300 20; run start >/dev/null; own 350 26; run end >/dev/null
eq "core and graphql twice, search once" "core org core repo graphql org graphql repo search org" "$(jq -r '[.resourceLogs[0].scopeLogs[0].logRecords[].attributes
  | map({key, value: .value.stringValue}) | from_entries | "\(.resource) \(.counter)"] | sort | join(" ")' "$T/srv/posts")"
eq "what the job spent is in the repository's" 50 "$(field $B core used_since_start)"
eq "for graphql too" 6 "$(field $B graphql used_since_start)"
fresh; budget 0 "$RESET"; own 300 20; run end >/dev/null
eq "an unused counter gets no line" 3 "$(jq '.resourceLogs[0].scopeLogs[0].logRecords | length' "$T/srv/posts")"
fresh; echo 500 > "$T/srv/gh.code"; echo '{}' > "$T/srv/gh.body"; own 300 20; run end >/dev/null
eq "the endpoint is down: the headers are enough" "2 300" "$(jq '.resourceLogs[0].scopeLogs[0].logRecords | length' "$T/srv/posts") $(field $B core used)"
fresh; budget 100; own 1000 20; echo 403 > "$T/srv/repo.code"; echo '{"message":"API rate limit exceeded"}' > "$T/srv/repo.body"; run end >/dev/null
eq "a refused repository call: nothing left" 0 "$(field $B core remaining)"
eq "and the error" '/graphql /repos/{owner}/{repo}' "$(jq -r '[.resourceLogs[0].scopeLogs[0].logRecords[].attributes[] | select(.key == "endpoint") | .value.stringValue] | sort | join(" ")' "$T/srv/posts")"
fresh; budget 100; echo '{"description":"API rate limit exceeded"}' > "$T/srv/repo.body"; run end >/dev/null
eq "a 200 from REST is never an error, whatever the repository says" 1 "$(grep -o github.api_rate_limited "$T/srv/posts" | wc -l | tr -d ' ')"

echo "== the difference is unknown, never guessed =="
fresh; budget 900; run start >/dev/null; budget 12 $((RESET + 3600)); run end >/dev/null
eq "a reset in between" window-reset "$(field $B core delta)"
eq "and no number" absent "$(field $B core used_since_start)"
fresh; budget 5; run end >/dev/null
eq "no start" no-start "$(field $B core delta)"
eq "the budget is still sent" 995 "$(field $B core remaining)"
fresh; budget 0 $((NOW + 3600)); run start >/dev/null; budget 7 $((NOW + 7300)); run end >/dev/null
eq "unused at the start, but a whole window ago" window-reset "$(field $B core delta)"

# shellcheck disable=SC2016  # a literal $
if grep -nE '\$(and|as|def|elif|else|end|foreach|if|import|include|label|module|or|reduce|then|try|catch)\b' "$HERE/lines.jq"; then bad "jq 1.6 takes no keyword as a variable"; else ok; fi

echo "== off, or not usable =="
for case in 'OTLP_KEY=' 'OTLP_URL=' 'GH_TOKEN=' 'OTLP_URL=http://example.com' 'OTLP_URL=https://a.example@b.example' \
            'OTLP_KEY=two words' 'RUNNER_TEMP='; do
  fresh; budget 1
  ( export "${case?}"; run start && run end ) > "$T/out"; eq "$case exits 0" 0 $?
  eq "$case: GitHub is not asked" 0 "$(count gets)"
  eq "$case: nothing is sent" 0 "$(count posts)"
  eq "$case: no state" "" "$(ls "$T/job")"
  eq "$case: gh is left alone" "" "$(cat "$T/path")"
done

echo "== the receiver =="
for code in 401 403 429 500 302; do
  fresh; budget 1; echo "$code" > "$T/srv/otlp.code"; run start >/dev/null
  out="$(run end)"; eq "receiver $code exits 0" 0 $?
  eq "receiver $code is said" "api-budget: not sent: the receiver answered $code" "$out"
  eq "receiver $code is not retried" 1 "$(count posts)"
done
fresh; budget 1; run start >/dev/null
out="$(OTLP_URL=http://127.0.0.1:1 run end)"; eq "receiver down exits 0" 0 $?
eq "receiver down is said" "api-budget: not sent: the receiver answered 000" "$out"
fresh; budget 1; run start >/dev/null; echo 20 > "$T/srv/otlp.sleep"
t=$(date +%s); run end >/dev/null; eq "receiver hangs exits 0" 0 $?; t=$(( $(date +%s) - t ))
if [ "$t" -le 5 ]; then ok; else bad "a hanging receiver held the job for ${t}s"; fi

echo "== GitHub says no to the read itself =="
L=github.api_rate_limited
fresh; budget 990; run start >/dev/null
echo 403 > "$T/srv/gh.code"; echo '{"message":"API rate limit exceeded for installation ID 99."}' > "$T/srv/gh.body"
printf 'X-RateLimit-Remaining: 0\nX-RateLimit-Reset: %s\nX-RateLimit-Resource: core\nX-Other: private\n' "$((NOW + 600))" > "$T/srv/gh.headers"
run end >/dev/null; eq "403 exits 0" 0 $?
eq "403 primary: status" 403 "$(field $L primary status)"
eq "403 primary: endpoint" /rate_limit "$(field $L primary endpoint)"
eq "403 primary: resource" core "$(field $L primary resource)"
w="$(field $L primary retry_after_s)"; left=$((NOW + 600 - $(date +%s)))
if [ "$w" -ge "$left" ] && [ "$w" -le $((left + 15)) ]; then ok; else bad "the wait comes from the reset: got $w"; fi
eq "no budget line without a budget" 1 "$(jq '.resourceLogs[0].scopeLogs[0].logRecords | length' "$T/srv/posts")"
if grep -q 'private\|installation ID' "$T/srv/posts"; then bad "a body or another header was sent"; else ok; fi
fresh; echo 429 > "$T/srv/gh.code"; echo '{}' > "$T/srv/gh.body"; printf 'Retry-After: 60\nX-RateLimit-Remaining: 700\n' > "$T/srv/gh.headers"
run start >/dev/null; budget 3; rm "$T/srv/gh.code"; run end >/dev/null
eq "429 at the start: secondary" 429 "$(field $L secondary status)"
eq "429: retry-after" 60 "$(field $L secondary retry_after_s)"
fresh; echo 429 > "$T/srv/gh.code"; echo '{}' > "$T/srv/gh.body"; printf 'X-RateLimit-Remaining: 700\n' > "$T/srv/gh.headers"
run end >/dev/null; eq "a 429 with budget left is the secondary limit" 429 "$(field $L secondary status)"
fresh; echo 429 > "$T/srv/gh.code"; echo '{}' > "$T/srv/gh.body"; printf 'Retry-After: 60\n' > "$T/srv/gh.headers"
run start >/dev/null; budget 3; rm "$T/srv/gh.code"; run end >/dev/null
eq "429 at the start: no difference" no-start "$(field $B core delta)"

echo "== gh, once the start put bin/gh on PATH =="
cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
[ -z "${STDIN:-}" ] || cat
printf 'out:%s\n' "$*"
[ -z "${ERR:-}" ] || echo "$ERR" >&2
exit "${RC:-0}"
SH
chmod +x "$T/bin/gh"
BARE="$PATH"; export PATH="$T/bin:$PATH"
gh_() { PATH="$HERE/bin:$PATH" "$BASH_BIN" "$HERE/bin/gh" "$@"; }
noted() { sed -n "${1:-1}p" "$T/job/api-budget/errors.jsonl" 2>/dev/null; }
fresh; budget 1; run start >/dev/null
eq "the start puts it on PATH" "$HERE/bin" "$(cat "$T/path")"
eq "and it runs" yes "$([ -x "$HERE/bin/gh" ] && echo yes)"
eq "output passes" "out:api /x --jq .a b" "$(gh_ api /x --jq '.a b')"
eq "stdin passes" "body" "$(echo body | STDIN=1 gh_ api /x --input - | sed -n 1p)"
RC=4 ERR='gh: Not Found (HTTP 404)' gh_ api /repos/a/b >/dev/null 2>"$T/err"; eq "the exit code passes" 4 $?
eq "stderr passes" 'gh: Not Found (HTTP 404)' "$(cat "$T/err")"
RC=1 ERR='gh: Resource not accessible by integration (HTTP 403)' gh_ api /repos/a/b >/dev/null 2>&1
RC=0 ERR='warning: API rate limit exceeded soon' gh_ api /repos/a/b >/dev/null 2>&1
eq "a 404, a missing permission and a call that worked are not rate limits" "" "$(noted)"
RC=1 ERR='gh: API rate limit exceeded for installation ID 7. (HTTP 403)' gh_ api --paginate "/repos/acme/widgets/actions/workflows/77/runs?actor=jane" --jq . >/dev/null 2>&1
GH_TOKEN=ghs_other RC=1 ERR='gh: You have exceeded a secondary rate limit. Please wait. (HTTP 403)' gh_ pr comment 5 --body 'hello jane' >/dev/null 2>&1
eq "nothing is left behind" "errors.jsonl github-token.id start.github-token.json" "$(cd "$T/job/api-budget" && echo *)"
run end >/dev/null
eq "primary endpoint" '/repos/{owner}/{repo}/actions/workflows/{}/runs' "$(field $L primary endpoint)"
eq "primary status" 403 "$(field $L primary status)"
eq "primary identity" github-token "$(field $L primary identity)"
eq "secondary endpoint" 'gh pr comment' "$(field $L secondary endpoint)"
eq "another installation token is the App" app "$(field $L secondary identity)"
if grep -qi 'jane\|ghs_\|exceeded\|installation' "$T/srv/posts"; then bad "an argument, a token or an error text was sent"; else ok; fi
eq "errors are sent once" "" "$(noted)"

fresh; budget 1; run start >/dev/null
export RC=1 ERR='gh: slow down (HTTP 429)'
GH_TOKEN=ghp_person gh_ api /x >/dev/null 2>&1; eq "a bare 429" "unknown person 429" "$(noted | jq -r '"\(.limit_kind) \(.identity) \(.status)"')"
GH_TOKEN='' GITHUB_TOKEN=ghs_secret gh_ api /x >/dev/null 2>&1; eq "GITHUB_TOKEN counts too" github-token "$(noted 2 | jq -r .identity)"
GH_TOKEN='' GITHUB_TOKEN='' gh_ api /x >/dev/null 2>&1; eq "no token" unknown "$(noted 3 | jq -r .identity)"
ERR='failed to get run: HTTP 429: Too Many Requests (https://api.github.com/repos/acme/widgets/actions/runs/1)' gh_ run view 1 >/dev/null 2>&1
eq "the other form of gh's errors" "unknown 429 gh run view" "$(noted 4 | jq -r '"\(.limit_kind) \(.status) \(.endpoint)"')"
gh_ browse acme >/dev/null 2>&1; eq "an argument is not a subcommand" gh "$(noted 5 | jq -r .endpoint)"
for _ in $(seq 55); do gh_ api /x >/dev/null 2>&1; done
eq "a loop over a spent budget is capped" 50 "$(wc -l < "$T/job/api-budget/errors.jsonl" | tr -d ' ')"
fresh; gh_ api /x >/dev/null 2>&1; eq "no state: gh's exit code" 1 $?
eq "no state: nothing is written" "" "$(ls "$T/job")"
fresh; budget 1; run start >/dev/null; chmod 500 "$T/job/api-budget"
eq "a directory it cannot write: gh still runs" "out:api /x" "$(gh_ api /x 2>/dev/null)"; chmod 700 "$T/job/api-budget"
unset RC ERR
mkdir -p "$T/other/api-budget/bin"; cp "$HERE/bin/gh" "$T/other/api-budget/bin/"
eq "a second copy of the hook is not the real gh" "out:api /x" "$(PATH="$T/other/api-budget/bin:$PATH" gh_ api /x)"
mkdir -p "$T/renamed"; cp "$HERE/bin/gh" "$T/renamed/"
eq "nor is this one under another directory name" "out:api /x" "$( (ulimit -t 5; RUNNER_TEMP=/nonexistent PATH="$T/renamed:$PATH" "$BASH_BIN" "$T/renamed/gh" api /x) )"
mkdir -p "$T/nogh"; ln -sf "$(command -v env)" "$(command -v bash)" "$T/nogh/"
PATH="$HERE/bin:$T/nogh" "$HERE/bin/gh" api /x >/dev/null 2>&1; eq "no gh behind it" 127 $?

echo "== the scripts of a job are covered without knowing =="
export ERR='gh: You have exceeded a secondary rate limit. (HTTP 403)' RC=1
while IFS='|' read -r name want script args; do
  fresh; budget 1; run start >/dev/null
  # shellcheck disable=SC2086  # args are words on purpose
  PATH="$(cat "$T/path"):$PATH" REPO=acme/widgets PR=5 SHA=0a1b2c3 POLICY=deps LABELS='' TITLE='' REQUIRED_CHECK='PR Checks' GITHUB_OUTPUT=/dev/null \
    "$BASH_BIN" "$HERE/../$script" $args >/dev/null 2>&1
  eq "$name" "$want" "$(noted | jq -r '"\(.limit_kind) \(.endpoint)"')"
done <<'ROWS'
factory|secondary /repos/{owner}/{repo}/issues|factory/factory.sh|sweep
merge-gate|secondary /repos/{owner}/{repo}|merge-gate/gate.sh|run
ROWS

echo "== no name survives in an endpoint =="
while IFS='|' read -r path want; do
  fresh; budget 1; run start >/dev/null
  gh_ api "$path" >/dev/null 2>&1
  eq "$path" "$want" "$(noted | jq -r .endpoint)"
done <<'ROWS'
/repos/actions/issues/pulls/12/commits|/repos/{owner}/{repo}/pulls/{}/commits
/repos/o/r/contents/clients/acme/actions.yml?ref=x|/repos/{owner}/{repo}/contents/{}
/repos/o/r/git/refs/heads/feat/acme|/repos/{owner}/{repo}/git/refs/{}
/repos/o/r/compare/main...issues|/repos/{owner}/{repo}/compare/{}
/repos/o/r/collaborators/jane/permission|/repos/{owner}/{repo}/collaborators/{}/permission
/orgs/issues/teams/reviewers/members|/orgs/{org}/teams/{}/members
/users/jane|/users/{user}
/repos/o/r/commits/0a1b2c3/check-runs#x|/repos/{owner}/{repo}/commits/{}/check-runs
https://api.github.com/repos/acme/widgets/issues/9/labels?x=y|/repos/{owner}/{repo}/issues/{}/labels/{}
repos/acme/widgets|/repos/{owner}/{repo}
//repos/acme|/repos/{}
graphql|/graphql
/|/
*|/{}
ROWS
unset ERR RC; PATH="$BARE"

echo; echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
