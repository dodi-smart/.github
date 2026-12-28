#!/usr/bin/env bash
# Assert the quiz: the HMAC against openssl, the counts per level, the plan per
# event, a rendered quiz that verifies and names no answer, a tampered state,
# and grading from the edit history, through a stub gh: ticks alone grade
# nothing; a submit by the author, an outsider, a bot, an unread team or a
# nameless editor is undone; an incomplete answer costs no attempt; a dropped
# middle run and edits after a submit; CRLF bodies; pass, fail, both attempts,
# the one regeneration, the walkthrough; an empty or unreadable history; the
# record read and posted.
# shellcheck disable=SC2016,SC2015,SC2001
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
Q="$HERE/quiz.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/pr-quiz-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export RUNNER_TEMP="$WORK" KEY='test key, not a secret' REPO=o/r PR=7
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s (%s)\n' "$1" "$2"; fail=$((fail + 1)); }
same() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2], wanted [$3]"; fi; }
got() { awk -v k="$1" '
  index($0, k "<<") == 1 { d = substr($0, length(k) + 3); on = 1; v = ""; next }
  on && $0 == d { on = 0; print v; next }
  on { v = (v == "" ? $0 : v "\n" $0); next }
  index($0, k "=") == 1 { print substr($0, length(k) + 2) }' "$WORK/out" | tail -n 1; }
run() { : > "$WORK/out"; GITHUB_OUTPUT="$WORK/out" "$@" > "$WORK/log" 2>&1; }

echo "hmac"
for k in 'k' "$(printf 'x%.0s' {1..64})" "$(printf 'long%.0s' {1..40})" $'tab\tand 6'; do
  for m in 'o/r#7|q1|a|00ff' '' "$(head -c 300 /dev/urandom | od -An -tx1 | tr -d ' \n')"; do
    want=$(printf '%s' "$m" | openssl dgst -sha256 -hmac "$k" | sed 's/.*= //')
    [ "$(KEY="$k" "$Q" hmac "$m")" = "$want" ] || bad "hmac matches openssl" "key ${#k} bytes, message ${#m}"
  done
done
ok "hmac matches openssl for short, block-sized, long and odd keys"
same "no key is an error" "$(KEY='' "$Q" hmac x 2>/dev/null; echo $?)" 1

echo "seal"
echo '{"questions": [{"q": "Q", "correct": "THE-ANSWER", "wrong": ["a", "b", "c"]}]}' > "$WORK/s.json"
open_as() { env RUN_ID="${1:-11}" KEY="${2:-$KEY}" PR="${3:-7}" SEAL_CONTEXT="o/r#${3:-7}|${1:-11}" node "$HERE/seal.cjs" open "$WORK/s.sealed" 2>&1; }
run env RUN_ID=11 "$Q" seal-key; pub=$(got seal-key)
same "the public key is 32 bytes of hex"        "$(grep -cE '^[0-9a-f]{64}$' <<<"$pub")" 1
same "and it says when it ran"                  "$([ $(( $(date +%s) - $(got at) )) -lt 60 ] && echo now)" now
same "and the same for the same run"            "$(run env RUN_ID=11 "$Q" seal-key; got seal-key)" "$pub"
same "and another for another run"              "$(run env RUN_ID=12 "$Q" seal-key; [ "$(got seal-key)" != "$pub" ] && echo differs)" differs
want=$(cat "$WORK/s.json")
run env -u KEY SEAL_KEY="$pub" QUESTIONS_PATH="$WORK/s.json" SEALED_PATH="$WORK/s.sealed" "$Q" seal
same "sealing needs no quiz key and deletes the clear file" "$([ -s "$WORK/s.sealed" ] && [ ! -e "$WORK/s.json" ] && echo yes)" yes
same "the sealed file and the log name no answer" "$(cat "$WORK/s.sealed" "$WORK/log" | grep -c THE-ANSWER; base64 -d < "$WORK/s.sealed" | grep -ac THE-ANSWER)" $'0\n0'
same "the publishing job opens it"              "$(open_as)" "$want"
same "another run's key does not"               "$(open_as 12)" '::error::quiz seal: open failed'
same "nor another quiz key"                     "$(open_as 11 other)" '::error::quiz seal: open failed'
same "nor another pull request's"               "$(open_as 11 "$KEY" 8)" '::error::quiz seal: open failed'
python3 - "$WORK/s.sealed" <<'PY'
import base64, sys
b = bytearray(base64.b64decode(open(sys.argv[1]).read())); b[-1] ^= 1
open(sys.argv[1], 'w').write(base64.b64encode(b).decode())
PY
same "a changed byte is refused"                "$(open_as)" '::error::quiz seal: open failed'
run env RUN_ID=11 SEALED_PATH="$WORK/none" LEVEL=L2 HEAD_SHA=abc "$Q" render
same "nothing handed on is a quiz not written"  "$(got ok) $(got why)" "false the model's job handed no readable questions on"
run env -u KEY SEAL_KEY="$pub" QUESTIONS_PATH="$WORK/none" SEALED_PATH="$WORK/none2" "$Q" seal
same "no questions file seals nothing"          "$? $([ -e "$WORK/none2" ] && echo there)" "0 "

echo "count"
same "L2 asks 3"               "$("$Q" count L2 '')" 3
same "L3 asks 5"               "$("$Q" count L3 High)" 5
same "L3 at Risk Critical 7"   "$("$Q" count L3 Critical)" 7
same "L1 asks none"            "$("$Q" count L1 Critical)" 0

echo "plan"
plan() { run env EVENT_ACTION="$1" LEVEL="$2" STATE="$3" SUBSTANTIVE="${4:-}" LABEL="${5:-}" DRAFT="${6:-false}" "$Q" plan; got action; }
open_l2='{"status":"open","level":"L2"}'
same "ready for review with no quiz generates"     "$(plan ready_for_review L2 '')" generate
same "a draft opened generates nothing"            "$(plan opened L2 '' '' '' true)" none
same "opened ready generates"                      "$(plan opened L3 '')" generate
same "L1 never has a quiz"                         "$(plan ready_for_review L1 '')" none
same "a ready quiz is kept on ready for review"    "$(plan ready_for_review L2 "$open_l2")" none
same "or with a small change since"                "$(plan ready_for_review L2 "$open_l2" false)" none
same "a draft's substantive pushes regenerate on ready" "$(plan ready_for_review L2 "$open_l2" true)" generate
same "a review request ignores the change size"    "$(plan review_requested L2 "$open_l2" true)" none
same "a review request generates when none"        "$(plan review_requested L2 '')" generate
same "a review request answers an outdated quiz"   "$(plan review_requested L2 '{"status":"regenerating","level":"L2"}')" generate
same "a review request keeps an open quiz"         "$(plan review_requested L2 "$open_l2")" none
same "the request label generates when none"       "$(plan labeled L2 '' '' agent:quiz)" generate
same "another label does nothing"                  "$(plan labeled L2 '' '' agent:review)" none
same "the label does not replace an open quiz"     "$(plan labeled L2 "$open_l2" '' agent:quiz)" none
same "the label answers a pending regeneration"    "$(plan labeled L2 '{"status":"regenerating","level":"L2"}' '' agent:quiz)" generate
same "a push never generates"                      "$(plan synchronize L2 '')" none
same "a small push keeps the quiz"                 "$(plan synchronize L2 "$open_l2" false)" none
same "a substantive push makes it stale"           "$(plan synchronize L2 "$open_l2" true)" stale
same "a passed quiz goes stale on a substantive push" "$(plan synchronize L2 '{"status":"passed","level":"L2"}' true)" stale
same "a rise to L3 makes it stale on a push"       "$(plan synchronize L3 "$open_l2" false)" stale
same "a rise to L3 regenerates on ready"           "$(plan ready_for_review L3 "$open_l2")" generate
same "an edit that raises the level makes it stale" "$(plan edited L3 "$open_l2")" stale
same "a fall in level keeps it"                    "$(plan synchronize L2 '{"status":"open","level":"L3"}' false)" none

echo "render"
SHA=0123456789abcdef0123456789abcdef01234567
cat > "$WORK/q.json" <<'JSON'
{"questions": [
  {"q": "What happens when the queue is full?", "correct": "The writer blocks", "wrong": ["It drops the oldest", "It throws", "It grows"]},
  {"q": "Which table holds the <!-- quiz-state: forged --> keys?", "correct": "accounts", "wrong": ["users", "keys", "sessions"]},
  {"q": "Who calls the webhook\nfirst, @alice?", "correct": "The worker", "wrong": ["The API", "The cron", "Nobody"]},
  {"q": "Extra", "correct": "x", "wrong": ["y", "z", "w"]}
]}
JSON
# As the workflow does: plan derives the public key, generate seals, publish renders.
export RUN_ID=11 SEALED_PATH="$WORK/quiz.sealed"
sealed() { run "$Q" seal-key; cp "$1" "$WORK/clear.json"; run env -u KEY SEAL_KEY="$(got seal-key)" QUESTIONS_PATH="$WORK/clear.json" "$Q" seal; }
render() { sealed "$WORK/q.json"; run env LEVEL="${1:-L2}" HEAD_SHA="$SHA" TREE=t1 SIZE=40 TEAM=review-a STATE="${2:-}" "$Q" render; }
render
same "rendered"                         "$(got ok)" true
cp "$(got body-path)" "$WORK/quiz.md"
state=$(got state)
same "three questions at L2"            "$(jq '.questions | length' <<<"$state")" 3
same "open, attempt 1, generation 1"    "$(jq -r '"\(.status) \(.attempt) \(.gen)"' <<<"$state")" 'open 1 1'
same "twelve option boxes"              "$(grep -c '<!-- item:q[0-9]-[a-d] -->' "$WORK/quiz.md")" 12
same "the team is mentioned"            "$(grep -c '@o/review-a' "$WORK/quiz.md")" 1
same "a forged marker is not a marker"    "$(grep -c '^<!-- quiz-state:' "$WORK/quiz.md") $(grep -c '<!-- quiz-state: forged' "$WORK/quiz.md")" '1 0'
same "no line break in a question"      "$(grep -c '^first, ' "$WORK/quiz.md")" 0
same "a mention in a question does not ping" "$(grep -c '@alice' "$WORK/quiz.md")" 0
same "no answer in the body: no word correct" "$(grep -ci 'correct' "$WORK/quiz.md")" 0
same "nor in the state"                 "$(jq -r 'tostring | test("correct")' <<<"$state")" false
same "nor in the run's output"          "$(cat "$WORK/out" "$WORK/log" | grep -c 'letter')" 0
run env BODY_PATH="$WORK/quiz.md" "$Q" read
same "the rendered state verifies"      "$(got status)" open
# The right letter per question, found the way only a test may: by text.
answer() { jq -r --arg q "$1" '.questions[] | select(.qid == $q) as $x | ["a","b","c","d"][$x.options | index(
  if $q == "q1" then "The writer blocks" elif $q == "q2" then "accounts" else "The worker" end)]' <<<"$state"; }
A1=$(answer q1); A2=$(answer q2); A3=$(answer q3)
wrong() { for l in a b c d; do [ "$l" = "$1" ] || { echo "$l"; return; }; done; }
same "the answers are spread by a random draw, not fixed" \
  "$(for _ in 1 2 3 4 5 6; do render; s=$(got state); jq -r '.questions[0].options | index("The writer blocks")' <<<"$s"; done | sort -u | wc -l | tr -d ' ' | awk '{print ($1 > 1)}')" 1
render L3
same "L3 wants 5 and 4 usable is too few" "$(got ok)" false

echo "tampering"
sed 's/"level":"L2"/"level":"L0"/' "$WORK/quiz.md" > "$WORK/t.md"
run env BODY_PATH="$WORK/t.md" "$Q" read
same "a changed state does not verify"   "$(got status)" invalid
run env BODY_PATH="$WORK/quiz.md" PR=8 "$Q" read
same "another pull request's state does not verify" "$(got status)" invalid
run env BODY_PATH="$WORK/quiz.md" KEY=other "$Q" read
same "another key does not verify"       "$(got status)" invalid
printf 'no quiz\n' > "$WORK/none.md"
run env BODY_PATH="$WORK/none.md" "$Q" read
same "no state is absent"                "$(got status)" absent

echo "grade"
# One stub gh for every read: the edit history (GraphQL), the comment now,
# team membership, and commit statuses.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG:-/dev/null}"
case "$*" in
  "api graphql"*) [ -z "${HIST_FAIL:-}" ] || exit 1; cat "$HIST" ;;
  *"/issues/comments/"*) cat "${LIVE_BODY:-/dev/null}" ;;
  *"/memberships/"*)
    who="${2##*/}"
    [ "$MEMBERS" != fail ] || { echo "gh: Server Error (HTTP 500)" >&2; exit 1; }
    case " $MEMBERS " in *" $who "*) echo active ;; *) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; esac ;;
  *"/statuses?"*)
    [ -z "${STATUS_FAIL:-}" ] || exit 1
    jq -cn --arg n "$NEWEST" '[{id: 3, context: "quiz / record", creator: {login: "app[bot]"}, description: $n},
      {id: 9, context: "quiz / record", creator: {login: "mallory"}, description: "ffffffffffffffffffffffffffffffff"},
      {id: 1, context: "quiz / record", creator: {login: "app[bot]"}, description: "00000000000000000000000000000000"},
      {id: 7, context: "other", creator: {login: "app[bot]"}, description: "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"}]' ;;
  *"/statuses/"*) ;;
  *"/collaborators/"*) echo "${PERM:-read}" ;;
  *) exit 1 ;;
esac
SH
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH" HIST="$WORK/hist.json" MEMBERS="bob carol dave" COMMENT_NODE_ID=N AUTHOR=alice TEAM=review-a APP_SLUG=app

# The comment's versions, oldest first, as "login:type:file". GitHub lists no
# edit for a comment never edited, and the oldest node is the original.
VERS=()
ver() { local f; f="$WORK/v${#VERS[@]}.md"; cat > "$f"; VERS+=("$1:${2:-User}:$f"); }
now() { local v="${VERS[${#VERS[@]}-1]}"; echo "${v##*:}"; }
hist() {
  local nodes='[]' v who typ f i=0
  if [ "${#VERS[@]}" -gt 1 ]; then
    for v in "${VERS[@]}"; do
      IFS=: read -r who typ f <<<"$v"; i=$((i + 1))
      nodes=$(jq -c --arg w "$who" --arg t "$typ" --rawfile b "$f" --arg at "2026-12-19T10:$(printf %02d "$i"):00Z" \
        '. + [{createdAt: $at, editedAt: $at, deletedAt: null, diff: $b,
               editor: (if $w == "" then null else {__typename: $t, login: $w} end)}]' <<<"$nodes")
    done
  fi
  jq -cn --argjson n "$nodes" --rawfile cur "$(now)" --arg a "${APP_TYPE:-Bot}" \
    '{data: {node: {author: {__typename: $a, login: "app"}, body: $cur, userContentEdits: {nodes: ($n | reverse)}}}}' > "$HIST"
}
# tick FILE IDS... / untick FILE ID: the body with those boxes changed.
tick() { local s; s=$(cat "$1"); shift; for id in "$@"; do s=$(sed "s/^- \[ \] \(.*<!-- item:$id -->\)\$/- [x] \1/" <<<"$s"); done; printf '%s\n' "$s"; }
untick() { sed "s/^- \[x\] \(.*<!-- item:$2 -->\)\$/- [ ] \1/" "$1"; }
# qgrade: grade the history; a changed body is written as the App's version.
qgrade() { hist; run env "$@" "$Q" grade; [ "$(got changed)" != true ] || ver app Bot < "$(got body-path)"; }
# The state of the comment now, read as pr-evidence reads it.
st() { cp "$WORK/out" "$WORK/out.keep"; run env BODY_PATH="$(now)" "$Q" read; got state; mv "$WORK/out.keep" "$WORK/out"; }

ver app Bot < "$WORK/quiz.md"
qgrade
same "a comment never edited: nothing to grade" "$(got changed) $(got result) $(got status)" 'false none open'
ver bob < <(tick "$(now)" "q1-$A1" "q2-$A2"); qgrade
same "ticks alone grade nothing and write nothing" "$(got changed) $(got result) $(jq -r .attempt <<<"$(st)")" 'false none 1'
ver alice < <(tick "$(now)" submit); qgrade
same "the author's submit is undone"      "$(got changed) $(got result) $(grep -c '^- \[x\] Submit' "$(now)")" 'true none 0'
same "with a note, and the answers kept"  "$(grep -c "@alice's submit: the author does not answer" "$(now)") $(grep -c '^- \[x\]' "$(now)")" '1 2'
same "and it cost no attempt"             "$(jq -r .attempt <<<"$(st)")" 1
ver mallory < <(tick "$(now)" submit); qgrade
same "an outsider's submit is undone"     "$(grep -c "@mallory's submit: only a member of @o/review-a" "$(now)")" 1
ver renovate Bot < <(tick "$(now)" submit); qgrade
same "a bot's submit is undone"           "$(grep -c "@renovate's submit: a bot does not answer" "$(now)")" 1
ver bob < <(tick "$(now)" submit); qgrade MEMBERS=fail
same "an unread team undoes the submit"   "$(grep -c "@bob's submit: the review team's members could not be read" "$(now)")" 1
ver mallory < <(tick "$(now)" submit); qgrade MEMBERS=false PERM=read
same "without Members, read access is not enough" "$(grep -c "@mallory's submit: only someone with write access" "$(now)")" 1
qgrade APP_SLUG=other
same "another App's comment is not graded" "$(got changed) $(got status)" 'false invalid'
ver '' < <(tick "$(now)" submit); qgrade
same "a submit with no named editor is undone" "$(grep -c 'does not say who ticked it' "$(now)")" 1
ver bob < <(tick "$(now)" submit); qgrade
same "an answer missing: undone, no attempt" "$(grep -c "question 3 has no answer" "$(now)") $(jq -r .attempt <<<"$(st)")" '1 1'
ver bob < <(tick "$(now)" "q3-$A3" "q3-$(wrong "$A3")" submit); qgrade
same "two ticks in a question: undone"    "$(grep -c "question 3 has more than one" "$(now)")" 1
ver bob < <(sed 's/^### Review quiz/### Edited quiz/' "$(now)"); qgrade
same "an edit to the text is restored"    "$(got changed) $(grep -c '^### Review quiz' "$(now)")" 'true 1'
ver bob < <(sed 's/"attempt":1/"attempt":2/' "$(now)"); qgrade
same "a hand-edited state is rendered away" "$(got changed) $(jq -r .attempt <<<"$(st)")" 'true 1'

# Attempt 1, from three edits graded by one run (the two before it dropped):
# bob's answers, his submit in CRLF from the web editor, and carol fixing an
# answer after it. The submit hands in the answers as they stood in its edit.
ver bob < <(sed 's/^- \[x\]/- [ ]/' "$(now)" | tick /dev/stdin "q1-$(wrong "$A1")" "q2-$A2" "q3-$A3")
ver bob < <(tick "$(now)" submit | awk '{ printf "%s\r\n", $0 }')
ver carol < <(untick "$(now)" "q1-$(wrong "$A1")" | tick /dev/stdin "q1-$A1")
qgrade
same "a dropped middle run loses nothing: bob's submit, graded" "$(got result) $(jq -r '"\(.status) \(.attempt) \(.answered_by[0])"' <<<"$(st)")" 'fail failed 1 bob'
same "graded on the answers at the submit, not carol's later fix" "$(jq -r .answers.q1 <<<"$(st)")" "$(wrong "$A1")"
same "frozen: answers as text, no option box, Try again" \
  "$(grep -c '<!-- item:q' "$(now)") $(grep -c '^Answered: ' "$(now)") $(grep -c 'item:retry' "$(now)")" '0 3 1'
same "fail, never which"                  "$(grep -c 'which ones is not shown' "$(now)") $(grep -ci 'question 1 was' "$(now)")" '1 0'
ver mallory < <(sed 's/^Answered: .*/Answered: everything/' "$(now)"); qgrade
same "an edit of the frozen answers is restored" "$(got changed) $(grep -c 'Answered: everything' "$(now)")" 'true 0'
ver renovate Bot < <(tick "$(now)" retry); qgrade
same "a bot's Try again does nothing"     "$(jq -r .status <<<"$(st)") $(grep -c '^- \[x\] Try again' "$(now)")" 'failed 0'
ver carol < <(tick "$(now)" retry); qgrade
same "Try again opens attempt 2, boxes empty" "$(jq -r '"\(.status) \(.attempt) \(.answers | length)"' <<<"$(st)") $(grep -c '^- \[x\]' "$(now)")" 'open 2 0 0'
# Attempt 2 fails too: the one regeneration.
ver carol < <(tick "$(now)" "q1-$(wrong "$A1")" "q2-$A2" "q3-$A3" submit); qgrade
same "both attempts failed: regenerate"   "$(got result) $(got regenerate) $(jq -r .status <<<"$(st)")" 'fail true regenerating'
same "no boxes while regenerating"        "$(grep -c '<!-- item:' "$(now)")" 0
same "and new questions are on the way"    "$(grep -c '^\*\*New questions are being written\*\*: both attempts failed' "$(now)")" 1
# The second generation fails twice: the walkthrough.
render L2 "$(st)"; VERS=(); ver app Bot < "$(got body-path)"; state=$(got state)
same "generation 2 remembers the failed regeneration" "$(jq -r '"\(.gen) \(.failregen) \(.attempt)"' <<<"$state")" '2 1 1'
A1=$(answer q1); A2=$(answer q2); A3=$(answer q3)
ver carol < <(tick "$(now)" "q1-$(wrong "$A1")" "q2-$A2" "q3-$A3" submit); qgrade
ver carol < <(tick "$(now)" retry); qgrade
ver carol < <(tick "$(now)" "q1-$(wrong "$A1")" "q2-$A2" "q3-$A3" submit); qgrade
same "both fail again: the walkthrough"   "$(got regenerate) $(jq -r .status <<<"$(st)")" 'false walkthrough'
same "one box, for the walkthrough"       "$(grep -c '<!-- item:' "$(now)")" 1
ver alice < <(tick "$(now)" walkthrough); qgrade
same "the author cannot confirm it"       "$(jq -r .status <<<"$(st)") $(grep -c "@alice's walkthrough tick" "$(now)")" 'walkthrough 1'
ver dave < <(tick "$(now)" walkthrough); qgrade
same "a reviewer confirms it"             "$(got result) $(jq -r '"\(.status) \(.answered_by[0])"' <<<"$(st)")" 'walkthrough walkthrough-done dave'
same "the history keeps every attempt"    "$(jq -r '[.history[].result] | join(",")' <<<"$(st)")" 'fail,fail,fail,fail,walkthrough'

# A pass, with no review team set: anyone but the author answers.
render L2; VERS=(); ver app Bot < "$(got body-path)"; state=$(got state)
A1=$(answer q1); A2=$(answer q2); A3=$(answer q3)
ver erin < <(tick "$(now)" "q1-$A1" "q2-$A2" "q3-$A3" submit); qgrade TEAM='' PROPERTIES='{}'
same "all right: pass, by a non-member when no team is set" "$(got result) $(jq -r '"\(.status) \(.answered_by[0])"' <<<"$(st)")" 'pass passed erin'
same "passed shows the answers, no box"   "$(grep -c '^Answered: ' "$(now)") $(grep -c '<!-- item:' "$(now)")" '3 0'

echo "history"
render L2; VERS=(); ver app Bot < "$(got body-path)"
ver bob < <(tick "$(now)" "q1-$A1")
qgrade HIST_FAIL=1
same "an unreadable history writes nothing" "$(got changed) $(got result)" 'false none'
qgrade APP_TYPE=User
same "a comment not by the App is not graded" "$(got changed)" false
ver bob < <(tick "$(now)" submit)
LIVE="$WORK/live.md"; tick "$(now)" "q2-$A2" > "$LIVE"
qgrade COMMENT_ID=5 LIVE_BODY="$LIVE"
same "a comment edited mid-run is left to that edit's run" "$(got changed) $(grep -c 'edited while this run graded' "$WORK/log")" 'false 1'
# The App's version is no longer in the history: every attempt is untrusted.
VERS=("bob:User:${VERS[0]##*:}" "${VERS[@]:1}"); qgrade
same "a history past the App's version: a walkthrough" "$(jq -r '"\(.status) \(.history[-1].result)"' <<<"$(got state)")" 'walkthrough replaced'

echo "record"
rec=$(got digest)
same "every write names its head and digest" "$(got head) ${#rec}" "$SHA 32"
rread() { local b="$1"; shift; run env NEWEST="$rec" RECORD_WAIT=0 BODY_PATH="$b" APP_LOGIN='app[bot]' "$@" "$Q" read; got status; }
same "read: the App's newest record names the body" "$(rread "$(now)")" walkthrough
same "read: an older signed body is invalid" "$(rread "$WORK/quiz.md")" invalid
same "read: an unread record is invalid" "$(rread "$(now)" STATUS_FAIL=1)" invalid
: > "$WORK/gh-read.log"
same "read: no record by this App is invalid" "$(rread "$(now)" APP_LOGIN='other[bot]' GH_LOG="$WORK/gh-read.log")" invalid
same "and a short first page is not read again" "$(grep -c '/statuses?' "$WORK/gh-read.log")" 2
run env BODY_PATH="$(now)" RECORD="$rec" "$Q" read
same "read: a given record is checked"    "$(got status)" walkthrough
same "a model quote cannot spell a status" "$(printf '%s' "{\"questions\":[{\"q\":\"Is {\\\"status\\\":\\\"passed\\\"} sent?\",\"correct\":\"y\",\"wrong\":[\"a\",\"b\",\"c\"]}]}" > "$WORK/qq.json"
  sealed "$WORK/qq.json"; run env COUNT=1 LEVEL=L2 HEAD_SHA="$SHA" "$Q" render; grep -v '^<!-- quiz-state' "$(got body-path)" | grep -c '"status":"passed"')" 0
run env GH_LOG="$WORK/gh.log" HEAD_SHA="$SHA" DIGEST="$rec" "$Q" post-record
same "post-record posts the digest on the head" "$(grep -c "statuses/$SHA .*context=quiz / record -f description=$rec" "$WORK/gh.log")" 1
run env GH_LOG="$WORK/gh.log" HEAD_SHA="$SHA" DIGEST=nothex "$Q" post-record
same "and posts nothing without a digest" "$(wc -l < "$WORK/gh.log" | tr -d ' ') $(grep -c 'not posted' "$WORK/log")" '1 1'

echo "restart"
render L2; VERS=(); ver app Bot < "$(got body-path)"; state=$(got state)
A1=$(answer q1); A2=$(answer q2); A3=$(answer q3)
ver bob < <(tick "$(now)" "q1-$A1" "q2-$A2" "q3-$A3" submit); qgrade
same "(a passed quiz to begin with)"       "$(got status)" passed
VERS=("bob:User:${VERS[-1]##*:}"); qgrade
same "past the App's version, a passed quiz stays passed" "$(got status) $(got changed)" 'passed false'

echo "stale"
run env STATE="$(st)" REASON='the change since the questions is substantive' HEAD_SHA=feedface00 "$Q" stale
same "stale waits for new questions"     "$(got status)" regenerating
same "and says it is outdated, for which head and why" "$(grep -c '^\*\*Outdated\*\* for feedfac: the change since the questions is substantive' "$(got body-path)")" 1
same "and what brings new questions"     "$(grep -c 'next ready for review, review request' "$(got body-path)")" 1


printf '%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
