#!/usr/bin/env bash
# Assert the evidence rules: the review team from the property, the one
# comment listing and whose comment counts, smoke freshness by tree, the
# checklist result, the required check, the gate per level, the substantive
# rule, the guide plan, the index comment and the merge record. `gh` is a stub
# that answers from files named by the endpoint.
# shellcheck disable=SC2016,SC2015
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
E="$HERE/evidence.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/pr-evidence-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export RUNNER_TEMP="$WORK"
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s (%s)\n' "$1" "$2"; fail=$((fail + 1)); }
same() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2], wanted [$3]"; fi; }
got() { awk -v k="$1" '
  index($0, k "<<") == 1 { d = substr($0, length(k) + 3); on = 1; v = ""; next }
  on && $0 == d { on = 0; print v; next }
  on { v = (v == "" ? $0 : v "\n" $0); next }
  index($0, k "=") == 1 { print substr($0, length(k) + 2) }' "$WORK/out" | tail -n 1; }
run() { : > "$WORK/out"; : > "$WORK/calls"; env GITHUB_OUTPUT="$WORK/out" PATH="$WORK/bin:$PATH" STUB_DIR="$WORK/stub" STUB_CALLS="$WORK/calls" "$@" > "$WORK/log" 2>&1; }

# The stub answers `gh api <path>` from $STUB_DIR/<path with / as _>, applying
# --jq when given, and fails when there is no such file (a 404), or with the
# text of <file>.err when that exists (any other failure).
mkdir -p "$WORK/bin" "$WORK/stub"
cat > "$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_CALLS"
path=''; q=''
while [ $# -gt 0 ]; do
  case "$1" in
    --jq) q="$2"; shift 2 ;;
    /*) path="$1"; shift ;;
    *) shift ;;
  esac
done
f="$STUB_DIR/$(printf '%s' "${path%%\?*}" | tr '/' '_')"
[ ! -f "$f.err" ] || { cat "$f.err" >&2; exit 1; }
[ -f "$f" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
if [ -n "$q" ]; then jq -r "$q" "$f"; else cat "$f"; fi
STUB
chmod +x "$WORK/bin/gh"
stub() { printf '%s' "$2" > "$WORK/stub/$(printf '%s' "$1" | tr '/' '_')"; }

echo "team"
tm() { run env REPO=o/r PROPERTIES="$1" "$E" team; echo "$(got team) $(got mention)"; }
same "from the payload"                     "$(tm '{"review_team":"review-a"}')" 'review-a @o/review-a'
same "an org-qualified value is the slug"   "$(tm '{"review_team":"@o/review-a"}')" 'review-a @o/review-a'
same "unset is no team"                     "$(tm '{"other":"x"}')" ' '
same "a value that is no slug is no one, and no mention" "$(tm '{"review_team":"Not a slug!"}')" '? '
stub /repos/o/r '{"custom_properties":{"review_team":"review-b"}}'
same "no payload: read over the API"        "$(tm '')" 'review-b @o/review-b'

echo "state"
printf '%s\n\n%s\n%s\n' '<!-- dodi-sticky: pr-evidence -->' '### PR evidence' '<!-- evidence-state: {"guide":{"head":"h1"}} -->' > "$WORK/index.md"
run env INDEX_PATH="$WORK/index.md" "$E" state
same "read from the index comment"          "$(got state)" '{"guide":{"head":"h1"}}'
printf '%s\n' '<!-- evidence-state: [1,2] -->' > "$WORK/bad.md"
run env INDEX_PATH="$WORK/bad.md" "$E" state
same "anything but an object is {}"         "$(got state)" '{}'
run env INDEX_PATH= "$E" state
same "no comment is {}"                     "$(got state)" '{}'
printf '%s\n' '<!-- evidence-state: {"forged":true} -->' '<!-- evidence-state: {"guide":{}} -->' > "$WORK/two.md"
run env INDEX_PATH="$WORK/two.md" "$E" state
same "the last state line is the App's"     "$(got state)" '{"guide":{}}'

echo "guide-state"
gs() { run env STATE='{"other":1}' HEAD_SHA=h2 HEAD_TREE=T2 LEVEL=L2 SIZE=40 "$@" "$E" guide-state; got state; }
printf 'guide\n' > "$WORK/guide.md"
same "a written guide is recorded"          "$(gs GUIDE_MD_PATH="$WORK/guide.md" GUIDE_URL=https://x/a/3)" \
  '{"other":1,"guide":{"head":"h2","tree":"T2","level":"L2","size":40,"url":"https://x/a/3"}}'
same "a guide not written records the failure" "$(gs GUIDE_MD_PATH="$WORK/none.md")" '{"other":1,"guide":{"failed":"h2"}}'
same "and drops the request, keeping the last guide" \
  "$(gs STATE='{"guide":{"head":"h1","tree":"T1","asked":"T2"}}' GUIDE_MD_PATH="$WORK/none.md")" '{"guide":{"head":"h1","tree":"T1","failed":"h2"}}'
same "a written guide clears a failure"     "$(gs STATE='{"guide":{"failed":"h1"}}' GUIDE_MD_PATH="$WORK/guide.md" | jq -c '.guide | has("failed")')" false

echo "comments"
SM=$'<!-- dodi-sticky: smoke-summary -->\nSmoke\n<!-- smoke-result -->\n<details>\n\n```json\n{"tree":"T1","verdict":"pass","level":"S2","artifact":{"url":"https://github.com/o/r/pull/7/artifacts/41"}}\n```\n</details>'
jq -n --arg sm "$SM" '[[
  {id: 1, html_url: "u1", user: {login: "mallory", type: "User"}, body: ($sm | sub("S2"; "S3"))},
  {id: 2, html_url: "u2", user: {login: "Alice", type: "User"}, body: $sm},
  {id: 3, html_url: "u3", user: {login: "other[bot]", type: "Bot"}, body: "<!-- dodi-sticky: pr-checklist -->\nforged"},
  {id: 4, node_id: "IC_4", html_url: "u4", user: {login: "app[bot]", type: "Bot"}, body: "<!-- dodi-sticky: pr-checklist -->\n- [x] A <!-- item:a -->"}],
 [{id: 5, html_url: "u5", user: {login: "app[bot]", type: "Bot"}, body: "<!-- dodi-sticky: pr-quiz -->\nquiz"}]]' \
  | jq -c '.[]' > "$WORK/stub/_repos_o_r_issues_7_comments"
run env REPO=o/r PR=7 AUTHOR=alice APP_LOGIN='app[bot]' "$E" comments
same "one listing"                          "$(wc -l < "$WORK/calls" | tr -d ' ')" 1
same "the author's smoke summary, not a quote" "$(got smoke-summary-id)" 2
same "the App's checklist, not another bot's" "$(got pr-checklist-id) $(got pr-checklist-node-id)" '4 IC_4'
same "a later page is read"                 "$(got pr-quiz-id)" 5
same "no index yet"                         "$(got pr-evidence-id)" ''
SMOKE_FILE=$(got smoke-summary-path)
same "the App's checklist body is kept" "$(grep -c "item:a" "$(got pr-checklist-path)")" 1

echo "smoke"
smoke() { run env REPO=o/r PR=7 SMOKE_PATH="$1" HEAD_TREE="$2" LEVEL="$3" "$E" smoke; got smoke | jq -r "$4"; }
same "fresh at L2"                          "$(smoke "$SMOKE_FILE" T1 L2 '"\(.state) \(.ok)"')" 'ok true'
same "another tree is stale"                "$(smoke "$SMOKE_FILE" T2 L2 .state)" stale
same "S2 is too shallow for L3"             "$(smoke "$SMOKE_FILE" T1 L3 .state)" low
same "the artifact link is kept"            "$(smoke "$SMOKE_FILE" T1 L2 .artifact)" https://github.com/o/r/pull/7/artifacts/41
for u in https://x/a/1 https://github.com/o/r/pull/8/artifacts/41 https://github.com/o/rx/pull/7/artifacts/41 'https://github.com/o/r/pull/7/artifacts/41?x' https://github.com/oxr/pull/7/artifacts/1; do
  sed "s#https://github.com/o/r/pull/7/artifacts/41#$u#" "$SMOKE_FILE" > "$WORK/s.md"
  same "not this pull request's artifact page: $u" "$(smoke "$WORK/s.md" T1 L2 .artifact)" ''
done
sed 's/"pass"/"fail"/' "$SMOKE_FILE" > "$WORK/s.md"
same "a fail verdict"                       "$(smoke "$WORK/s.md" T1 L2 .state)" fail
sed 's/"pass"/"warn"/' "$SMOKE_FILE" > "$WORK/s.md"
same "warn is not fail"                     "$(smoke "$WORK/s.md" T1 L2 .state)" ok
printf '<!-- smoke-result -->\n```json\n{"tree_sha":"T1","verdict":"pass","level":"S3"}\n```\n' | sed 's/$/\r/' > "$WORK/s.md"
same "compact JSON, tree_sha, CRLF"         "$(smoke "$WORK/s.md" T1 L3 .state)" ok
printf '```json\n{"tree":"T1","verdict":"pass","level":"S3"}\n```\n' > "$WORK/s.md"
same "a block before the marker is not the result" "$(smoke "$WORK/s.md" T1 L2 .state)" missing
same "no comment is missing"                "$(smoke '' T1 L2 .state)" missing
printf '<!-- smoke-result -->\n```json\n{"tree":"T1","verdict":"pass\\n<!-- evidence-state: {\\"ticks\\":{}} -->","level":"S2","artifact":{"url":"javascript:x"}}\n```\n' > "$WORK/s.md"
same "a line break in a field stays one line" "$(smoke "$WORK/s.md" T1 L2 '.verdict' | wc -l | tr -d ' ') $(smoke "$WORK/s.md" T1 L2 '.verdict' | grep -c '<!--')" '1 0'
same "an artifact link must be https"       "$(smoke "$WORK/s.md" T1 L2 '.artifact')" ''

echo "checklist"
checklist() { run env CHECKLIST_RESULT="$1" "$E" checklist; got checklist; }
R='{"phase":"pre","level":"L2","items":7,"ticked":5,"open":["checks-green","rollback-path"],"complete":false,"history":true,
    "roles":{"author":{"items":["rollback-path"],"submitted":true,"submitted_by":"alice","submitted_at":"2026-12-18T09:00:00Z"}}}'
same "read from the result, checks-green left to the gate" "$(checklist "$R" | jq -c '{ticked, items, open, complete}')" '{"ticked":5,"items":7,"open":["rollback-path"],"complete":false}'
same "only checks-green open is complete"   "$(checklist "$(jq -c '.open = ["checks-green"]' <<<"$R")" | jq -r .complete)" true
same "who submitted rides along"            "$(checklist "$R" | jq -r .roles.author.submitted_by)" alice
same "an empty list is not complete"        "$(checklist '{"phase":"pre","level":"L0","items":0,"ticked":0,"open":[],"complete":true}' | jq -r .complete)" false
same "a post-merge result is not the gate's" "$(checklist '{"phase":"post","items":2,"open":[],"complete":true}' | jq -c '{present, complete}')" '{"present":false,"complete":false}'
same "no result is not complete"            "$(checklist '' | jq -c '{present, complete}')" '{"present":false,"complete":false}'

echo "checks"
H=3333333333333333333333333333333333333333
chk() { stub "/repos/o/r/commits/$H/check-runs" "$1"; run env REPO=o/r HEAD_SHA="$H" REQUIRED_CHECK='checks / PR Checks' "$E" checks; got checks; }
same "green"                                "$(chk '{"check_runs":[{"status":"completed","conclusion":"success"}]}')" success
same "and asks for that check only"         "$(grep -c 'check_name=checks / PR Checks' "$WORK/calls")" 1
same "running is pending"                   "$(chk '{"check_runs":[{"status":"in_progress","conclusion":null}]}')" pending
same "none yet is pending"                  "$(chk '{"check_runs":[]}')" pending
same "red is failure"                       "$(chk '{"check_runs":[{"status":"completed","conclusion":"cancelled"}]}')" failure
rm -f "$WORK/stub/_repos_o_r_commits_${H}_check-runs"
same "unreadable is unknown"                "$(chk_none() { run env REPO=o/r HEAD_SHA="$H" REQUIRED_CHECK=x "$E" checks; got checks; }; chk_none)" unknown
run env REQUIRED_CHECK= "$E" checks
same "no required check is success, no call" "$(got checks) $(wc -l < "$WORK/calls" | tr -d ' ')" 'success 0'

echo "gate"
S_OK='{"state":"ok","ok":true}'; S_STALE='{"state":"stale","ok":false}'
C_DONE='{"present":true,"complete":true,"ticked":7,"items":7,"open":[]}'; C_OPEN='{"present":true,"complete":false,"ticked":5,"items":7,"open":["rollback"]}'
Q_PASS='{"status":"passed"}'; Q_OPEN='{"status":"open"}'
gate() { run env LEVEL="$1" SMOKE="$2" CHECKLIST="$3" QUIZ="$4" QUIZ_REQUIRED="${5:-false}" CHECKS="${6:-success}" "$E" gate; got state; }
same "L0: the checklist alone"              "$(gate L0 null "$C_DONE" null)" success
same "L0: an open checklist fails"          "$(gate L0 null "$C_OPEN" null)" failure
same "running checks: pending, not failure" "$(gate L0 null "$C_DONE" null false pending)" pending
same "and says what it waits for"           "$(got gate | jq -r '.blocking | join(";")')" 'checks pending'
same "red checks fail"                      "$(gate L0 null "$C_DONE" null false failure)" failure
same "unread checks fail"                   "$(gate L0 null "$C_DONE" null false unknown)" failure
same "pending with another blocker is failure" "$(gate L0 null "$C_OPEN" null false pending)" failure
same "L1: no smoke is fine"                 "$(gate L1 '{"state":"missing","ok":false}' "$C_DONE" null)" success
same "L1 says smoke is advisory"            "$(got description | grep -c 'smoke missing (advisory)')" 1
same "L2: stale smoke fails"                "$(gate L2 "$S_STALE" "$C_DONE" "$Q_OPEN")" failure
same "and says so"                          "$(got gate | jq -r '.blocking | join(";")')" 'smoke stale'
same "L2: fresh smoke, done list, open quiz (advisory)" "$(gate L2 "$S_OK" "$C_DONE" "$Q_OPEN")" success
same "L2: a required quiz is still advisory" "$(gate L2 "$S_OK" "$C_DONE" "$Q_OPEN" true)" success
same "and says so"                          "$(got description | grep -c 'quiz open (advisory)')" 1
same "L3: a required quiz that is open fails" "$(gate L3 "$S_OK" "$C_DONE" "$Q_OPEN" true)" failure
same "and blocks on it"                     "$(got gate | jq -r '.blocking | join(";")')" 'quiz open'
same "L3: a failed attempt is not a pass"   "$(gate L3 "$S_OK" "$C_DONE" '{"status":"failed"}' true)" failure
same "L3: without quiz-required it is advisory" "$(gate L3 "$S_OK" "$C_DONE" "$Q_OPEN")" success
same "L3: a required quiz passed"           "$(gate L3 "$S_OK" "$C_DONE" "$Q_PASS" true)" success
same "L3: a confirmed walkthrough counts"   "$(gate L3 "$S_OK" "$C_DONE" '{"status":"walkthrough-done"}' true)" success
same "L3: a missing checklist fails"        "$(gate L3 "$S_OK" '{"present":false,"complete":false,"open":[]}' "$Q_PASS")" failure
same "an unknown level fails"               "$(gate '' "$S_OK" "$C_DONE" null)" failure
gate L3 "$S_STALE" "$C_OPEN" "$Q_OPEN" true pending > /dev/null
same "the description fits a status"        "$(got description | awk '{print (length($0) <= 140)}')" 1

echo "substantive"
F=1111111111111111111111111111111111111111; T=2222222222222222222222222222222222222222
subst() { run env REPO=o/r FROM="$F" TO="$T" "$@" "$E" substantive; got substantive; }
same "the same tree never is"               "$(subst FROM_TREE=x TO_TREE=x)" false
same "and costs no call"                    "$(wc -l < "$WORK/calls" | tr -d ' ')" 0
stub "/repos/o/r/compare/$F...$T" '{"status":"ahead","files":[{"filename":"src/a.ts","changes":20},{"filename":"src/a.test.ts","changes":500},{"filename":"docs/x.md","changes":90},{"filename":"README.md","changes":40}]}'
same "20 lines of code and the rest tests and docs" "$(subst FROM_TREE=x TO_TREE=y)" false
stub "/repos/o/r/compare/$F...$T" '{"status":"ahead","files":[{"filename":"src/a.ts","changes":20},{"filename":"src/b.ts","changes":11},{"filename":"ios/AppTests.swift","changes":90}]}'
same "31 lines of code is"                  "$(subst FROM_TREE=x TO_TREE=y)" true
same "and the count is said"                "$(got lines)" 31
stub "/repos/o/r/compare/$F...$T" '{"status":"diverged","files":[{"filename":"src/a.ts","changes":900}]}'
same "a rebase: the size then and now, small" "$(subst FROM_SIZE=200 TO_SIZE=220)" false
same "a rebase: the size then and now, large" "$(subst FROM_SIZE=200 TO_SIZE=150)" true
rm -f "$WORK/stub/_repos_o_r_compare_$F...$T"
same "an unreadable compare falls back to the size" "$(subst FROM_SIZE=10 TO_SIZE=12)" false
stub /repos/o/r/pulls/7/files '[{"filename":"src/a.ts","changes":12},{"filename":"test/a.ts","changes":50},{"filename":"CHANGELOG.md","changes":3}]'
run env REPO=o/r PR=7 "$E" size
same "size counts code only"                "$(got size)" 12
stub "/repos/o/r/compare/$F...$T" '{"status":"diverged","files":[]}'
same "a rebase reads the size now when not given, large" "$(subst PR=7 FROM_SIZE=200)" true
same "and measures against it"              "$(got lines)" 188
same "a rebase reads the size now when not given, small" "$(subst PR=7 FROM_SIZE=5)" false

echo "guide plan"
gp() { run env EVENT_ACTION="$1" LEVEL="$2" GUIDE="$3" HEAD_TREE="${4:-T2}" SUBSTANTIVE="${5:-}" LABEL="${6:-}" "$E" guide-plan; got action; }
G='{"head":"h1","tree":"T1","level":"L2"}'
same "ready for review generates"           "$(gp ready_for_review L2 '')" generate
same "and records the tree it asked for"    "$(got asked)" T2
same "not at L0"                            "$(gp ready_for_review L0 '')" none
same "not again for the same tree"          "$(gp ready_for_review L2 "$G" T1)" none
same "not twice for a tree asked for"       "$(gp review_requested L2 '{"head":"h1","tree":"T1","level":"L2","asked":"T2"}' T2 true)" none
same "the request label generates"          "$(gp labeled L2 "$G" T1 '' agent:evidence)" generate
same "another label does nothing"           "$(gp labeled L2 '' T2 '' agent:quiz)" none
same "a push never generates"               "$(gp synchronize L2 "$G" T2 true)" none
same "and says the guide is outdated"       "$(got reason | grep -c outdated)" 1
same "a push with no guide waits too"       "$(gp synchronize L2 '' T2 true)" none
same "an edit never generates"              "$(gp edited L3 "$G" T2 true)" none
same "no guide yet: any later event asks"   "$(gp comment L2 '' T2)" generate
same "a finished check run asks too"        "$(gp checks L2 '' T2)" generate
same "not at merge"                         "$(gp closed L2 '' T2)" none
same "outdated: a review request asks"      "$(gp review_requested L2 "$G" T2 true)" generate
same "outdated: a smoke report asks"        "$(gp smoke L2 "$G" T2 true)" generate
same "outdated: ready for review asks"      "$(gp ready_for_review L2 "$G" T2 true)" generate
same "but not for a small change"           "$(gp review_requested L2 "$G" T2 false)" none
same "a rise in level asks on a trigger"    "$(gp ready_for_review L3 "$G" T2 false)" generate
same "outdated: another comment waits"      "$(gp comment L2 "$G" T2 true)" none
same "a failed guide is not retried alone"  "$(gp comment L2 '{"asked":"T2"}' T2)" none
same "but is on a trigger for a new tree"   "$(gp ready_for_review L2 '{"asked":"T1"}' T2)" generate
same "a recorded failure waits on a comment" "$(gp comment L2 '{"failed":"h2"}' T2)" none
same "and on a check run"                   "$(gp checks L2 '{"failed":"h2"}' T2)" none
same "and on a push"                        "$(gp synchronize L2 '{"failed":"h2"}' T2 true)" none
same "a review request retries it"          "$(gp review_requested L2 '{"failed":"h2"}' T2)" generate
same "for the same tree too"                "$(gp smoke L2 '{"failed":"h2"}' T2)" generate
same "so does the request label"            "$(gp labeled L2 '{"failed":"h2"}' T2 '' agent:evidence)" generate

echo "ask"
stub /repos/o/r/pulls/7/reviews '[]'
printf '%s' '{"user":{"login":"amy"},"requested_teams":[]}' > "$WORK/pr.json"
ak() { run env REPO=o/r PR=7 PR_PATH="$WORK/pr.json" TEAM="$1" STATE="$2" "$E" ask; echo "$(got ask) $(got record) $(grep -c reviews "$WORK/calls")"; }
same "no team: nothing"                     "$(ak '' '')" 'false false 0'
same "an unreadable team: nothing"          "$(ak '?' '')" 'false false 0'
same "not asked, no review: ask"            "$(ak core '{}')" 'true false 1'
same "asked before: never again, no read"   "$(ak core '{"requested":"core"}')" 'false true 0'
printf '%s' '{"user":{"login":"amy"},"requested_teams":[{"slug":"core"}]}' > "$WORK/pr.json"
same "already requested: recorded, no read" "$(ak core '{}')" 'false true 0'
printf '%s' '{"user":{"login":"amy"},"requested_teams":[]}' > "$WORK/pr.json"
stub /repos/o/r/pulls/7/reviews '[{"user":{"login":"amy"}}]'
same "the author's own review does not count" "$(ak core '{}')" 'true false 1'
stub /repos/o/r/pulls/7/reviews '[{"user":{"login":"app[bot]","type":"Bot"}}]'
same "an agent's review is not a person's"   "$(ak core '{}')" 'true false 1'
stub /repos/o/r/pulls/7/reviews '[{"user":{"login":"bob"}}]'
same "reviewed already: recorded, not asked" "$(ak core '{}')" 'false true 1'

echo "index"
printf '## Why\nBecause.\n<!-- guide:end -->\n' > "$WORK/g.md"
idx() { env STATE="$1" LEVEL=L2 REASONS='Risk unset' HEAD_SHA=abcdef0123 MENTION=@org/review-a \
          GATE='{"state":"failure","description":"L2: smoke stale"}' SMOKE='{"present":true,"fresh":false,"level":"S2","verdict":"pass","url":"u2","artifact":"a1"}' \
          CHECKLIST="$C_OPEN" QUIZ='{"status":"open","answered_by":[]}' CHECKLIST_URL=u4 QUIZ_URL=u5 "${@:2}" "$E" index; }
st_of() { sed -n 's/^<!-- evidence-state: \(.*\) -->$/\1/p' "$1"; }
idx '{"guide":{"head":"0000000","url":"https://g/1"}}' GUIDE_MD_PATH="$WORK/g.md" > "$WORK/index.md"
same "updated for the head"                 "$(grep -c '^### PR evidence · L2 · updated for abcdef0$' "$WORK/index.md")" 1
same "says Artifacts tab, then Preview"     "$(grep -c 'from the \*\*Artifacts\*\* tab, then click \*\*Preview\*\*' "$WORK/index.md")" 1
same "a stale smoke report says so"         "$(grep -c 'Smoke report.*\*\*outdated\*\*' "$WORK/index.md")" 1
same "an old guide says it predates the head" "$(grep -c 'Review guide | for 0000000, written before abcdef0: `agent:evidence` asks' "$WORK/index.md")" 1
same "every link is there"                  "$(grep -o '](\(u2\|a1\|https://g/1\|u4\|u5\))' "$WORK/index.md" | wc -l | tr -d ' ')" 5
same "the guide's Markdown is carried"      "$(grep -c '^## Why$' "$WORK/index.md")" 1
same "a marker in it cannot end the block"  "$(grep -c '^<!-- guide:end -->$' "$WORK/index.md")" 1
same "the state rides along"                "$(st_of "$WORK/index.md" | jq -r .guide.url)" https://g/1
same "with the head it is for"              "$(st_of "$WORK/index.md" | jq -r .head)" abcdef0123
# The guide job spliced a newer guide in after this run read the comment.
idx '{"guide":{"head":"abcdef0123"}}' > "$WORK/cur.md"
idx '{"guide":{"head":"0000000","url":"https://g/0"},"requested":"review-a"}' INDEX_PATH="$WORK/cur.md" > "$WORK/index2.md"
same "the guide's state is the comment's now" "$(st_of "$WORK/index2.md" | jq -c '[.guide.head, .requested]')" '["abcdef0123","review-a"]'
same "a current guide is not outdated"      "$(grep -c 'Review guide.*written before' "$WORK/index2.md")" 0
idx '{"guide":{"head":"abcdef0123"}}' INDEX_PATH="$WORK/index.md" > "$WORK/index2.md"
same "the guide is kept from the old comment" "$(grep -c '^## Why$' "$WORK/index2.md")" 1
idx '{}' GUIDE_ASKED=T9 REQUESTED=review-a RECORD_URL=https://r/1 > "$WORK/index3.md"
same "a guide asked for is being written"   "$(grep -c '^| Review guide | being written | |$' "$WORK/index3.md")" 1
same "the state records the tree asked for" "$(st_of "$WORK/index3.md" | jq -r .guide.asked)" T9
same "and the team once asked"              "$(st_of "$WORK/index3.md" | jq -r .requested)" review-a
same "and the merge record"                 "$(st_of "$WORK/index3.md" | jq -r .record)" https://r/1
same "whose row stays"                      "$(idx "$(st_of "$WORK/index3.md")" | grep -c '^| Merge record .*(https://r/1)')" 1
same "no guide yet says so"                 "$(idx '{}' | grep -c '^| Review guide | none yet | |$')" 1
same "a failed guide says so"               "$(idx '{"guide":{"failed":"feedface00"}}' | grep -c '^| Review guide | \*\*could not be written\*\* for feedfac: `agent:evidence` asks again')" 1
same "asked again, it is being written"     "$(idx '{"guide":{"failed":"feedface00"}}' GUIDE_ASKED=T9 | grep -c '^| Review guide | being written | |$')" 1
same "a failed new one keeps the old guide" "$(idx '{"guide":{"head":"abcdef0123","url":"https://g/1","failed":"feedface00"}}' | grep -c '^| Review guide | for abcdef0; a new one \*\*could not be written\*\* for feedfac | \[artifact\](https://g/1) |$')" 1
same "no guide row at L0"                   "$(idx '{}' LEVEL=L0 | grep -c 'Review guide')" 0
same "an outdated quiz says for which head" "$(idx '{}' QUIZ='{"status":"regenerating","outdated":"feedface00","answered_by":[]}' | grep -c '^| Quiz | \*\*outdated\*\* for feedfac')" 1
same "a required quiz is advisory at L2"    "$(idx '{}' QUIZ_REQUIRED=true | grep -c '^| Quiz | open (advisory) |')" 1
same "and required at L3"                   "$(idx '{}' QUIZ_REQUIRED=true LEVEL=L3 | grep -c '^| Quiz | open |')" 1

echo "splice"
# The comment as it is now, newer than the run that asked for the guide: its
# gate and checklist must survive the splice untouched.
{ printf '<!-- dodi-sticky: pr-evidence -->\n\n'
  idx '{"guide":{"asked":"T2"}}' GATE='{"state":"success","description":"L2: all green"}'; } > "$WORK/now.md"
printf '## New guide\n' > "$WORK/g2.md"
NEW='{"head":"abcdef0123","guide":{"head":"abcdef0123","tree":"T2","url":"https://g/2"}}'
run env STATE="$NEW" LEVEL=L2 INDEX_PATH="$WORK/now.md" GUIDE_MD_PATH="$WORK/g2.md" "$E" splice; cp "$WORK/log" "$WORK/sp.md"
same "the newer gate is kept"               "$(grep -c 'L2: all green' "$WORK/sp.md")" 1
same "no marker in the body"                "$(grep -c 'dodi-sticky' "$WORK/sp.md")" 0
same "the guide row is replaced in place"   "$(grep -c '^| Review guide | for abcdef0 | \[artifact\](https://g/2) |$' "$WORK/sp.md") $(grep -c 'Review guide |' "$WORK/sp.md")" '1 1'
same "and sits before the checklist"        "$(grep -n '^| Review guide\|^| Checklist' "$WORK/sp.md" | cut -d: -f2 | tr -d '| ' | cut -c1-6 | paste -sd, -)" 'Review,Checkl'
same "the Markdown is added"                "$(grep -c '^## New guide$' "$WORK/sp.md")" 1
same "the state is the new one, once"       "$(grep -c 'evidence-state' "$WORK/sp.md") $(st_of "$WORK/sp.md" | jq -r .guide.url)" '1 https://g/2'
{ printf '<!-- dodi-sticky: pr-evidence -->\n\n'; cat "$WORK/sp.md"; } > "$WORK/now2.md"
printf '## Newer\n' > "$WORK/g2.md"
run env STATE="$NEW" LEVEL=L2 INDEX_PATH="$WORK/now2.md" GUIDE_MD_PATH="$WORK/g2.md" "$E" splice; cp "$WORK/log" "$WORK/sp2.md"
same "a second splice replaces the Markdown" "$(grep -c '^## New guide$' "$WORK/sp2.md") $(grep -c '^## Newer$' "$WORK/sp2.md") $(grep -c '<details>' "$WORK/sp2.md")" '0 1 1'
grep -v 'New\|Newer' "$WORK/sp.md" > "$WORK/a"; grep -v 'New\|Newer' "$WORK/sp2.md" > "$WORK/b"
same "and changes nothing else"             "$(cmp -s "$WORK/a" "$WORK/b" && echo same)" same
# A comment holds 65,536 characters, so a long guide is cut to whole lines.
for ((i = 0; i < 1000; i++)); do printf 'line %03d %090d\n' "$i" 0; done > "$WORK/g-long.md"
run env STATE="$NEW" LEVEL=L2 INDEX_PATH="$WORK/now2.md" GUIDE_MD_PATH="$WORK/g-long.md" "$E" splice; cp "$WORK/log" "$WORK/sp-long.md"
same "a long guide is cut to fit a comment"  "$([ "$(wc -c < "$WORK/sp-long.md")" -lt 45000 ] && grep -cE '^line [0-9]{3} 0{90}$' "$WORK/sp-long.md")" 400
run env STATE='{"guide":{"head":"abcdef0123","url":"https://g/2","failed":"feedface00"}}' LEVEL=L2 INDEX_PATH="$WORK/now2.md" GUIDE_MD_PATH="$WORK/none.md" "$E" splice
same "a failed guide keeps the last one's Markdown" "$(grep -c '^## New guide$' "$WORK/log") $(grep -c '<details>' "$WORK/log") $(grep -c 'could not be written' "$WORK/log")" '1 1 1'
run env STATE="$NEW" LEVEL=L2 INDEX_PATH="$WORK/none.md" GUIDE_MD_PATH="$WORK/g2.md" "$E" splice
same "no comment yet: the guide and state alone" "$(grep -c '^## Newer$' "$WORK/log") $(grep -c 'evidence-state' "$WORK/log")" '1 1'

echo "record"
jq -n '{number: 7, title: "feat: x", merged_by: {login: "carol"}, merged_at: "2026-12-19T10:00:00Z",
        base: {ref: "develop", sha: "bbbbbbbbbb"}, head: {sha: "hhhhhhhhhh"}, merge_commit_sha: "mmmmmmmmmm"}' > "$WORK/pr.json"
env PR_PATH="$WORK/pr.json" LEVEL=L3 REASONS='a migration' HEAD_TREE=tttttttttt APP_LOGIN='app[bot]' \
  CHECKLIST='{"present":true,"items":10,"ticked":9,"open":["security-closed"],"roles":{"author":{"submitted":true,"submitted_by":"alice","submitted_at":"2026-12-18T09:00:00Z"},"reviewer":{"submitted":false,"submitted_by":"","submitted_at":""}}}' \
  QUIZ='{"status":"passed","gen":1,"attempt":2,"attempts":2,"answered_by":["bob"],"history":[{"gen":1,"attempt":1,"result":"fail","by":"bob","at":"2026-12-18T10:00:00Z"},{"gen":1,"attempt":2,"result":"pass","by":"bob","at":"2026-12-18T11:00:00Z"}]}' \
  SMOKE='{"present":true,"fresh":true,"level":"S3","verdict":"pass","blockers":0,"artifact":"a1"}' \
  STATUSES='[{"context":"review / verdict","state":"failure","creator":"app[bot]","id":1},{"context":"review / verdict","state":"success","creator":"app[bot]","id":2},{"context":"review / verdict","state":"success","creator":"mallory","id":3}]' \
  "$E" record > "$WORK/record.md"
same "the title line"                       "$(sed -n 1p "$WORK/record.md")" '# Merge record · PR-7'
same "merged by and when"                   "$(grep -c 'Merged by @carol on 19.12.2026 into `develop`' "$WORK/record.md")" 1
same "the SHAs"                             "$(grep -c '`hhhhhhh`, tree `ttttttt`' "$WORK/record.md") $(grep -c '`mmmmmmm`' "$WORK/record.md")" '1 1'
same "the App's newest verdict only"        "$(grep '^- `review / verdict`' "$WORK/record.md")" '- `review / verdict`: success'
same "the checklist's count and open items" "$(grep -c '^9 of 10 ticked; open: security-closed.$' "$WORK/record.md")" 1
same "who submitted each section"           "$(grep -c '^| author | @alice, 18.12.2026 |$' "$WORK/record.md") $(grep -c '^| reviewer | _not submitted_ |$' "$WORK/record.md")" '1 1'
same "the quiz and its attempts"            "$(grep -c '^passed, generation 1, attempt 2 of 2, by @bob.$' "$WORK/record.md") $(grep -c '^- generation 1, attempt' "$WORK/record.md")" '1 2'
same "the smoke result"                     "$(grep -c '^S3 pass, on the merged tree' "$WORK/record.md")" 1
mkdir -p "$WORK/down"; printf '#!/bin/sh\nexit 1\n' > "$WORK/down/gh"; chmod +x "$WORK/down/gh"
env PATH="$WORK/down:$PATH" PR_PATH="$WORK/pr.json" REPO=o/r LEVEL=L1 APP_LOGIN='app[bot]' "$E" record > "$WORK/record.md"
same "unread verdicts are not \"none\""     "$(sed -n '/^## Verdicts/{n;n;p;}' "$WORK/record.md")" 'The verdicts could not be read.'

printf '%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
