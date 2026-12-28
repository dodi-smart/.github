#!/usr/bin/env bash
# Regression tests for the agent gate.
#
# The gate is the org's security boundary. `agent:no-touch` stops every agent
# workflow, first and with no exemption. That is a claim about behaviour, so it
# is asserted rather than reviewed. The first block below is the one that
# matters. If any row in it proceeds, the kill switch is broken, and the fix is
# not "adjust the test".
#
# Run: actions/agent-gate/test.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# An explicit template is required: BSD/macOS `mktemp -d` with no template
# ignores TMPDIR and uses _CS_DARWIN_USER_TEMP_DIR. This org runs macOS
# runners, so that difference is not hypothetical.
TMP="$(mktemp -d "${TMPDIR:-/tmp}/agent-gate-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
unset NUMBER GITHUB_EVENT_PATH
case_() {
  local want="$1" desc="$2"
  export GITHUB_OUTPUT="$TMP/out"; : > "$GITHUB_OUTPUT"
  LABELS="$3" EVENT="$4" ACTION="$5" LABEL="$6" REQUEST="$7" AUTHOR="$8" DRAFT="$9" \
  COMMENT="${10}" COMMANDS="${11}" BOTS="${12}" SKIPDRAFT="${13}" FILES="${14}" \
  MENTION="${15:-}" EXCLUDE="${16:-}" EVENTS="${17:-}" \
    bash "$HERE/gate.sh" >"$TMP/log" 2>&1
  local got reason mark
  got=$(grep '^proceed=' "$GITHUB_OUTPUT" | tail -1 | cut -d= -f2)
  reason=$(grep '^reason=' "$GITHUB_OUTPUT" | tail -1 | cut -d= -f2-)
  if [ "$got" = "$want" ]; then mark="ok  "; pass=$((pass+1))
  else mark="FAIL"; fail=$((fail+1)); fi
  printf '  %s %-46s proceed=%-6s %s\n' "$mark" "$desc" "$got" "$reason"
}

echo "== kill switch: agent:no-touch beats everything =="
case_ false "no-touch + labeled agent:triage"   '["agent:no-touch","agent:triage"]' issues labeled agent:triage agent:triage alice false '' 'triage plan' allow false ''
case_ false "no-touch + workflow_dispatch"      '["agent:no-touch"]' workflow_dispatch '' '' agent:triage alice false '' 'triage plan' allow false ''
case_ false "no-touch + @claude triage"         '["agent:no-touch"]' issue_comment created '' agent:triage alice false '@claude triage now' 'triage plan' allow false ''
case_ false "no-touch + PR ready_for_review"    '["agent:no-touch"]' pull_request ready_for_review '' agent:review alice false '' '' reject true 'src/a.ts'
case_ false "no-touch + renovate PR"            '["agent:no-touch"]' pull_request opened '' agent:review 'renovate[bot]' false '' '' only true ''

echo "== triage =="
case_ true  "labeled agent:triage"              '["agent:triage"]' issues labeled agent:triage agent:triage alice false '' 'triage plan' allow false ''
case_ false "labeled some other label"          '["bug"]' issues labeled bug agent:triage alice false '' 'triage plan' allow false ''
case_ true  "issue opened by a human"           '[]' issues opened '' agent:triage alice false '' 'triage plan' allow false ''
case_ true  "comment @claude triage"            '[]' issue_comment created '' agent:triage alice false '@claude triage this' 'triage plan' allow false ''
case_ true  "comment @claude plan"              '[]' issue_comment created '' agent:triage alice false 'please @claude plan it' 'triage plan' allow false ''
case_ false "comment /triage (verb retired)"    '[]' issue_comment created '' agent:triage alice false '/triage' 'triage plan' allow false ''
case_ false "comment @claude <anything else>"   '[]' issue_comment created '' agent:triage alice false '@claude what is this' 'triage plan' allow false ''

echo "== triage: an answer to Needs info (answer-prefix) =="
answer() { ANSWER_PREFIX='needs:' case_ "$1" "$2" "$3" issue_comment created '' agent:triage alice false "$4" 'triage plan' allow false ''; }
answer true  "plain comment, needs:customer on it"  '["needs:customer"]' 'They want it weekly, not daily.'
answer false "plain comment, no needs:* label"      '["area:web"]'       'They want it weekly, not daily.'
answer false "no-touch beats an answer"             '["agent:no-touch","needs:info"]' 'Here is the answer.'
answer false "@claude <other> is not an answer"     '["needs:info"]'     '@claude what does this mean?'
answer false "nor is one in brackets"              '["needs:info"]'     'Weekly. (@claude can you check this?)'
answer true  "an answer with an address in it"     '["needs:info"]'     'Ask someone@claude.ai, they know.'
# shellcheck disable=SC2016  # the backticks are the text
answer true  "an answer that quotes a mention"     '["needs:info"]'     'I typed `@claude` and nothing happened.'
answer true  "@claude triage still wins as triage"  '["needs:info"]'     '@claude triage'
case_ false "answer-prefix unset: plain comment stops" '["needs:info"]' issue_comment created '' agent:triage alice false 'Here is the answer.' 'triage plan' allow false ''
mode_of() { grep '^mode=' "$GITHUB_OUTPUT" | tail -1 | cut -d= -f2; }
answer true  "answer mode is reported"              '["needs:repro"]'    'Steps: open, click, crash.'
if [ "$(mode_of)" = answer ]; then echo "  ok   mode=answer"; pass=$((pass+1)); else echo "  FAIL mode=$(mode_of), wanted answer"; fail=$((fail+1)); fi

echo "== bots: request (a bot's issue runs only when someone asks) =="
case_ false "bot issue opened"                  '[]' issues opened '' agent:triage 'github-actions[bot]' false '' 'triage plan' request false ''
case_ false "bot issue reopened"                '[]' issues reopened '' agent:triage 'renovate[bot]' false '' 'triage plan' request false ''
case_ true  "bot issue, labeled agent:triage"   '["agent:triage"]' issues labeled agent:triage agent:triage 'github-actions[bot]' false '' 'triage plan' request false ''
case_ true  "bot issue, @claude triage"         '[]' issue_comment created '' agent:triage 'github-actions[bot]' false '@claude triage' 'triage plan' request false ''
ANSWER_PREFIX='needs:' case_ true "bot issue, an answer" '["needs:info"]' issue_comment created '' agent:triage 'github-actions[bot]' false 'here it is' 'triage plan' request false ''
case_ true  "human issue opened"                '[]' issues opened '' agent:triage alice false '' 'triage plan' request false ''
case_ false "no-touch beats a request"          '["agent:no-touch","agent:triage"]' issues labeled agent:triage agent:triage 'github-actions[bot]' false '' 'triage plan' request false ''

echo "== pr review =="
case_ false "draft PR"                          '[]' pull_request ready_for_review '' agent:review alice true '' '' reject true 'src/a.ts'
case_ false "renovate PR (deps-verify owns it)" '[]' pull_request opened '' agent:review 'renovate[bot]' false '' '' reject true 'p.json'
case_ false "docs-only change"                  '[]' pull_request ready_for_review '' agent:review alice false '' '' reject true 'README.md
docs/x.md'
case_ true  "docs + code"                       '[]' pull_request ready_for_review '' agent:review alice false '' '' reject true 'README.md
src/a.ts'
printf 'README.md\ndocs/x.md\n' > "$TMP/docs"; printf 'README.md\nsrc/a.ts\n' > "$TMP/mixed"
FILES_PATH="$TMP/docs"  case_ false "docs-only change, from changed-files-path" '[]' pull_request ready_for_review '' agent:review alice false '' '' reject true ''
FILES_PATH="$TMP/mixed" case_ true  "docs + code, from changed-files-path"      '[]' pull_request ready_for_review '' agent:review alice false '' '' reject true ''
case_ true  "labeled agent:review"              '["agent:review"]' pull_request labeled agent:review agent:review alice false '' '' reject true 'src/a.ts'

echo "== deps-verify (bots: only) =="
case_ true  "renovate PR"                       '[]' pull_request opened '' agent:review 'renovate[bot]' false '' '' only true ''
case_ false "human PR"                          '[]' pull_request opened '' agent:review alice false '' '' only true ''
case_ true  "dependabot PR"                     '[]' pull_request synchronize '' agent:review 'dependabot[bot]' false '' '' only true ''
case_ true  "renovate + labeled agent:review"   '[]' pull_request labeled agent:review agent:review 'renovate[bot]' false '' '' only true ''
case_ false "renovate + labeled deps:major"     '[]' pull_request labeled deps:major agent:review 'renovate[bot]' false '' '' only true ''
case_ false "claude[bot] PR"                    '[]' pull_request opened '' agent:review 'claude[bot]' false '' '' only true ''
case_ false "claude[bot] + labeled agent:review" '[]' pull_request labeled agent:review agent:review 'claude[bot]' false '' '' only true ''

echo "== claude-assist (mention, minus the verbs other workflows own) =="
assist() { case_ "$1" "$2" '[]' issue_comment created '' '' alice false "$3" '' allow false '' '@claude' 'triage plan implement'; }
assist true  "@claude <free-form question>"     '@claude what does this function do?'
assist false "@claude triage  (triage owns it)" '@claude triage this please'
assist false "@claude plan    (triage owns it)" 'hey @claude plan it out'
assist false "@claude implement (implement owns it)" '@claude implement the plan'
assist false "comment with no mention"          'just a normal comment'
assist true  "a mention before punctuation"     $'Thanks.\n@claude, why?'
assist true  "a mention at the end"             'what about this, @claude'
assist true  "a mention in brackets"            '(@claude can you check this?)'
assist true  "a bold mention"                   '**@claude** please look'
assist true  "a mention in italics"             '_@claude_ please look'
assist true  "a mention closing a sentence"     'over to you, @claude.'
assist true  "a mention in another case"        '@Claude please look'
assist false "a domain on its own"              'the docs are at @claude.ai'
assist false "an address in brackets"           '(someone@claude.ai)'
assist false "an address"                       'mail someone@claude.ai'
# shellcheck disable=SC2016  # the backticks are the text
assist false "a quoted mention"                 'type `@claude` to ask'
assist false "a longer name"                    '@claude-foo have a look'
case_ false "no-touch + @claude free-form"      '["agent:no-touch"]' issue_comment created '' '' alice false '@claude help' '' allow false '' '@claude' 'triage plan implement'

echo "== events allow-list (issue-triage shape) =="
# Same arguments as a triage caller: bots allowed, no draft rule, three events.
triage_ev() { case_ "$1" "$2" "${3:-[]}" "$4" "$5" '' agent:triage alice false '@claude triage' 'triage plan' allow false '' '' '' 'issues issue_comment workflow_dispatch'; }
triage_ev false "human PR review"                   '[]' pull_request_review submitted
triage_ev false "human PR review comment"           '[]' pull_request_review_comment created
triage_ev true  "issue opened"                      '[]' issues opened
triage_ev true  "comment @claude triage"            '[]' issue_comment created
triage_ev true  "workflow_dispatch"                 '[]' workflow_dispatch ''
triage_ev false "no-touch beats an allowed event"   '["agent:no-touch"]' issues opened
triage_ev false "no-touch + review event"           '["agent:no-touch"]' pull_request_review submitted
case_ true  "empty events allows any event"     '[]' pull_request_review submitted '' agent:triage alice false '' '' allow false ''

# pr-iterate's sweep runs on a schedule with no PR, so no labels and no number.
case_ true "pr-iterate: a schedule event proceeds with no PR" '[]' schedule '' '' agent:iterate '' false '' '' allow false '' '' '' 'pull_request workflow_run status schedule workflow_dispatch'

# author-kind is written before every rule, so it is set on a stopped run too.
# $1 want, $2 author, $3 labels, $4 bots
kind_() {
  export GITHUB_OUTPUT="$TMP/out"; : > "$GITHUB_OUTPUT"
  LABELS="$3" EVENT=pull_request ACTION=opened LABEL='' REQUEST='' AUTHOR="$2" DRAFT=false \
  COMMENT='' COMMANDS='' BOTS="$4" SKIPDRAFT=false FILES='' \
    bash "$HERE/gate.sh" >"$TMP/log" 2>&1
  local got mark
  got=$(grep '^author-kind=' "$GITHUB_OUTPUT" | tail -1 | cut -d= -f2)
  if [ "$got" = "$1" ]; then mark="ok  "; pass=$((pass+1))
  else mark="FAIL"; fail=$((fail+1)); fi
  printf '  %s %-46s kind=%s\n' "$mark" "$2 ($4${3:+, stopped})" "$got"
}
echo "== author-kind =="
for b in allow reject only; do
  kind_ dependency 'renovate[bot]'        '[]' "$b"
  kind_ dependency 'app/renovate'         '[]' "$b"
  kind_ dependency 'dependabot[bot]'      '[]' "$b"
  kind_ agent      'claude[bot]'          '[]' "$b"
  kind_ automation 'github-actions[bot]'  '[]' "$b"
  kind_ automation 'some-org-app[bot]'    '[]' "$b"
  kind_ automation 'app/some-org-app'     '[]' "$b"
  kind_ human      'alice'                '[]' "$b"
  kind_ human      'renovate-fan'         '[]' "$b"
  kind_ human      ''                     '[]' "$b"
done
kind_ dependency 'renovate[bot]'  '["agent:no-touch"]' allow
kind_ agent      'claude[bot]'    '["agent:no-touch"]' allow
kind_ human      'alice'          '["agent:no-touch"]' allow
# `reject` keeps meaning any non-human, `only` any dependency bot.
case_ false "reject: github-actions[bot]"       '[]' pull_request opened '' agent:review 'github-actions[bot]' false '' '' reject true ''
case_ false "reject: app/some-org-app"          '[]' pull_request opened '' agent:review 'app/some-org-app' false '' '' reject true ''
case_ false "only: github-actions[bot]"         '[]' pull_request opened '' agent:review 'github-actions[bot]' false '' '' only true ''
case_ true  "reject: human"                     '[]' pull_request opened '' agent:review alice false '' '' reject true ''

# The list callers hand to claude-code-action names every dependency login.
export GITHUB_OUTPUT="$TMP/out"; : > "$GITHUB_OUTPUT"
LABELS='[]' EVENT=pull_request ACTION=opened LABEL='' REQUEST='' AUTHOR=alice DRAFT=false \
  COMMENT='' COMMANDS='' BOTS=allow SKIPDRAFT=false FILES='' bash "$HERE/gate.sh" >/dev/null 2>&1
list=$(grep '^dependency-bots=' "$GITHUB_OUTPUT" | cut -d= -f2-)
for login in 'renovate[bot]' 'dependabot[bot]' 'app/renovate'; do
  case ",$list," in
    *",$login,"*) pass=$((pass+1)); printf '  ok   dependency-bots names %s\n' "$login" ;;
    *) fail=$((fail+1)); printf '  FAIL dependency-bots lacks %s (%s)\n' "$login" "$list" ;;
  esac
done

# The live label read. A fake `gh` on PATH answers from $FAKE_GH_LABELS, fails
# when that is "FAIL", and records every call.
mkdir "$TMP/bin"
cat > "$TMP/bin/gh" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_GH_LOG"
case "$*" in
  *"/collaborators/"*) [ "${FAKE_GH_PERMISSION:-}" = "FAIL" ] && exit 1
                       printf '%s' "${FAKE_GH_PERMISSION:-}"; exit 0 ;;
esac
[ "$FAKE_GH_LABELS" = "FAIL" ] && exit 1
printf '%s' "$FAKE_GH_LABELS"
FAKE
chmod +x "$TMP/bin/gh"

# $1 want proceed, $2 desc, $3 payload labels, $4 NUMBER override, $5 fake gh
# answer, $6 want warning (yes|no), $7 want gh calls, $8 event payload number
live_() {
  export GITHUB_OUTPUT="$TMP/out"; : > "$GITHUB_OUTPUT"
  : > "$TMP/gh.log"
  local ev=""
  if [ -n "${8:-}" ]; then ev="$TMP/event.json"; printf '{"pull_request":{"number":%s}}' "$8" > "$ev"; fi
  PATH="$TMP/bin:$PATH" FAKE_GH_LOG="$TMP/gh.log" FAKE_GH_LABELS="$5" REPO=o/r NUMBER="$4" GITHUB_EVENT_PATH="$ev" \
  LABELS="$3" EVENT=pull_request ACTION=synchronize LABEL='' REQUEST='' AUTHOR=alice DRAFT=false \
  COMMENT='' COMMANDS='' BOTS=allow SKIPDRAFT=false FILES='' \
    bash "$HERE/gate.sh" >"$TMP/log" 2>&1
  local got warned calls mark
  got=$(grep '^proceed=' "$GITHUB_OUTPUT" | tail -1 | cut -d= -f2)
  if grep -q '^::warning' "$TMP/log"; then warned=yes; else warned=no; fi
  calls=$(wc -l < "$TMP/gh.log" | tr -d ' ')
  if [ "$got" = "$1" ] && [ "$warned" = "$6" ] && [ "$calls" = "$7" ]; then mark="ok  "; pass=$((pass+1))
  else mark="FAIL"; fail=$((fail+1)); fi
  printf '  %s %-46s proceed=%-6s warning=%s gh-calls=%s\n' "$mark" "$2" "$got" "$warned" "$calls"
}
echo "== live labels (a re-run replays a stale payload) =="
live_ false "live no-touch stops a would-proceed run" '["bug"]' ''  '["bug","agent:no-touch"]' no  1 7
live_ true  "failed read proceeds with a warning"     '["bug"]' ''  FAIL                       yes 1 7
live_ false "payload no-touch makes no gh call"       '["agent:no-touch"]' '' '[]'             no  0 7
live_ true  "no number makes no gh call"              '["bug"]' ''  '["agent:no-touch"]'       no  0
live_ false "override number is used"                 '["bug"]' 9   '["agent:no-touch"]'       no  1
if ! grep -q '/issues/9/labels' "$TMP/gh.log"; then echo "  FAIL override number not queried"; fail=$((fail+1)); fi

echo "== public repo: only members and writers may start an agent =="
# Org secrets reach public repos, so a stranger's issue, comment or review must
# never start a run. The sender authors the event's item (the comment on an
# issue_comment, else the issue); the issue itself is a stranger's. The fake gh
# answers the permission read from $FAKE_GH_PERMISSION. EV, ACT, LBLS and LBL
# override the event (default: an issue opened).
# $1 want, $2 desc, $3 private, $4 sender, $5 sender type, $6 the sender's
# author_association, $7 permission answer, $8 want permission reads
pub_() {
  local item=issue; [ "${EV:-issues}" = issue_comment ] && item=comment
  jq -n --argjson p "$3" --arg s "$4" --arg t "$5" --arg a "$6" --arg item "$item" '{
      repository: {private: $p},
      sender: (if $s == "" then null else {login: $s, type: $t} end),
      issue: {user: {login: "stranger"}, author_association: "NONE"}
    } | .[$item] = {user: {login: $s}, author_association: $a}' > "$TMP/public.json"
  : > "$TMP/gh.log"
  PATH="$TMP/bin:$PATH" FAKE_GH_LOG="$TMP/gh.log" FAKE_GH_LABELS='[]' FAKE_GH_PERMISSION="$7" \
  REPO=o/r GITHUB_EVENT_PATH="$TMP/public.json" \
    case_ "$1" "$2" "${LBLS:-[]}" "${EV:-issues}" "${ACT-opened}" "${LBL:-}" agent:triage stranger false \
      '@claude triage' 'triage plan' allow false ''
  local calls; calls=$(grep -c '/collaborators/' "$TMP/gh.log")
  [ "$calls" = "$8" ] || { echo "  FAIL   ^ made $calls permission reads, wanted $8"; fail=$((fail+1)); }
}
pub_ false "stranger opens an issue"              false stranger User NONE         read     1
pub_ false "stranger, not even read"              false stranger User NONE         none     1
pub_ false "permission read fails: stop"          false stranger User NONE         FAIL     1
EV=issue_comment ACT=created \
pub_ false "stranger comments @claude triage"     false stranger User NONE         read     1
LBLS='["agent:triage"]' ACT=labeled LBL=agent:triage \
pub_ false "triage collaborator labels it"        false helper   User NONE         triage   1
pub_ false "read-only collaborator"               false helper   User COLLABORATOR read     1
pub_ true  "org member opens an issue"            false member   User MEMBER       ''       0
pub_ true  "org owner opens an issue"             false owner    User OWNER        ''       0
EV=issue_comment ACT=created \
pub_ true  "member comments on a stranger's issue" false member  User MEMBER       ''       0
pub_ true  "collaborator with write"              false writer   User COLLABORATOR write    1
pub_ true  "maintainer"                           false keeper   User NONE         maintain 1
LBLS='["agent:triage"]' ACT=labeled LBL=agent:triage \
pub_ true  "admin labels a stranger's issue"      false admin    User NONE         admin    1
pub_ true  "an App is left to rule 2"             false 'renovate[bot]' Bot NONE   none     0
EV=schedule ACT='' \
pub_ true  "no sender (a schedule)"               false ''       ''   ''           none     0
pub_ true  "private repo: no read, as before"     true  stranger User NONE         read     0
LBLS='["agent:no-touch"]' \
pub_ false "no-touch first: no permission read"   false stranger User NONE         read     0
LBLS='["bug"]' ACT=labeled LBL=bug \
pub_ false "a run that stops anyway reads nothing" false helper  User NONE         read     0

echo "== sender: the public-repo check alone, for judge and dispatch =="
# `gate.sh sender` (actions/sender-check) runs before a workflow that runs no
# agent mints the org App token. It judges the sender exactly as above, and
# makes no other call: no live label read, even with agent:no-touch on the PR,
# since judge and dispatch have no item of their own to stop on. ITEM names the
# payload key the sender authored (default: review, on a PR carrying no-touch).
# $1 want, $2 desc, $3 private, $4 sender, $5 sender type, $6 the sender's
# author_association, $7 permission answer, $8 want gh calls (all of them)
sen_() {
  jq -n --argjson p "$3" --arg s "$4" --arg t "$5" --arg a "$6" --arg item "${ITEM-review}" '{
      repository: {private: $p},
      sender: (if $s == "" then null else {login: $s, type: $t} end),
      pull_request: {number: 7, user: {login: "member"}, author_association: "MEMBER",
                     labels: [{name: "agent:no-touch"}]}
    } | if $item == "" then . else .[$item] = {user: {login: $s}, author_association: $a} end' > "$TMP/sender.json"
  export GITHUB_OUTPUT="$TMP/out"; : > "$GITHUB_OUTPUT"; : > "$TMP/gh.log"
  PATH="$TMP/bin:$PATH" FAKE_GH_LOG="$TMP/gh.log" FAKE_GH_LABELS='["agent:no-touch"]' FAKE_GH_PERMISSION="$7" \
  REPO=o/r GITHUB_EVENT_PATH="$TMP/sender.json" bash "$HERE/gate.sh" sender >"$TMP/log" 2>&1
  local got calls mark
  got=$(grep '^proceed=' "$GITHUB_OUTPUT" | tail -1 | cut -d= -f2)
  calls=$(wc -l < "$TMP/gh.log" | tr -d ' ')
  if [ "$got" = "$1" ] && [ "$calls" = "$8" ] && ! grep -q '/labels' "$TMP/gh.log"; then mark="ok  "; pass=$((pass+1))
  else mark="FAIL"; fail=$((fail+1)); fi
  printf '  %s %-46s proceed=%-6s gh-calls=%s\n' "$mark" "$2" "$got" "$calls"
}
sen_ false "stranger reviews a PR"                  false stranger User NONE         read     1
sen_ false "read-only collaborator reviews"         false helper   User COLLABORATOR read     1
sen_ false "permission read fails: stop"            false stranger User NONE         FAIL     1
ITEM=issue \
sen_ false "stranger edits their issue"             false stranger User NONE         none     1
ITEM=pull_request \
sen_ false "stranger pushes to a fork PR"           false stranger User CONTRIBUTOR  read     1
sen_ true  "the judge App's review"                 false 'dodi-judge[bot]' Bot NONE none     0
sen_ true  "collaborator with write reviews"        false writer   User COLLABORATOR write    1
ITEM='' \
sen_ true  "workflow_dispatch by a maintainer"      false keeper   User ''           maintain 1
ITEM='' \
sen_ true  "no sender (a schedule)"                 false ''       ''   ''           none     0
sen_ true  "private repo: no read at all"           true  stranger User NONE         read     0
# Only proceed, reason and mode: the agent rules below never ran.
sen_ true  "org member reviews"                     false member   User MEMBER       ''       0
if grep -qv '^\(proceed\|reason\|mode\)=' "$GITHUB_OUTPUT"; then
  echo "  FAIL   ^ sender mode wrote more than proceed, reason and mode"; fail=$((fail+1))
fi

echo "== kind: the one dependency-bot list, read by other scripts =="
kind_() {
  local got mark; got="$(bash "$HERE/gate.sh" kind "$2")"
  if [ "$got" = "$1" ]; then mark="ok  "; pass=$((pass+1)); else mark="FAIL"; fail=$((fail+1)); fi
  printf '  %s %-46s kind=%s\n' "$mark" "kind ${2:-<empty>}" "$got"
}
kind_ dependency 'renovate[bot]'
kind_ dependency 'app/renovate'
kind_ dependency 'Dependabot[bot]'
kind_ agent      'claude[bot]'
kind_ automation 'dodi-smart-github-assistant[bot]'
kind_ human      'alice'
kind_ human      ''

echo
echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
