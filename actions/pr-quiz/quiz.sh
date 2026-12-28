#!/usr/bin/env bash
# The review quiz: a few multiple-choice questions about a pull request, in a
# sticky comment, answered by a reviewer and graded by a script.
#
# The answer key never leaves the org secret. For each question the comment
# holds a nonce and HMAC-SHA256(KEY, "<owner/repo#n>|<qid>|<letter>|<nonce>")
# of the correct option's letter, so the grader can check an answer and nobody
# reading the comment, the run log or the API can work one out. The model that
# writes the questions names the right answer and three wrong ones; the script
# shuffles them with /dev/urandom, so not even the model's transcript says
# which letter is right.
#
# The comment is a view of a signed state: `<!-- quiz-state: JSON -->` and
# `<!-- quiz-sig: HMAC(KEY, "quiz-state/1|" + JSON) -->`. Every App write
# renders the whole body from the state, so an edit to the text, the state or
# the questions is undone.
#
# Answering works like the checklist's sections: a reviewer ticks one option
# per question, then Submit. Ticking options grades nothing. Whoever ticks
# Submit hands in the answers as they stood in that edit, and each submit is
# one attempt. Who did what is read from the comment's edit history
# (checklist.sh history), never from the event: each version there has its
# editor and its full body, so a run GitHub dropped from the queue loses
# nothing. The state is read only from the App's newest version, the baseline,
# which no person can write. The submitter is held to checklist.sh's reviewer
# rule: not a bot, not the author, a member of the `review_team` property's
# team (no team: anyone but the author). Any other submit is unticked, with a
# note. A submit is then frozen: the answers as text, pass or fail and never
# which answer was wrong, and a Try again box while an attempt remains. Two
# attempts, one regeneration, then a walkthrough box for a reviewer.
#
# A signature proves the App wrote a state once, not that it is the latest:
# the edit history holds every earlier body, and a reader of the comment as it
# is now (pr-evidence's gate) could be shown one pasted back. So every App
# write also posts a commit status, `quiz / record`, on the head the state
# names, its description the first 32 hex of the state's signature. Only the
# App posts it and a status cannot be edited or deleted, so the newest one the
# App posted names the one state that counts. `read` trusts a body only when
# it matches; grade needs no record, because it reads the baseline.
#
#   quiz.sh hmac MSG            -> hex HMAC-SHA256(KEY, MSG); for test.sh
#   quiz.sh count LEVEL RISK    -> questions for the level: L2 3, L3 5, L3 at Risk Critical 7, else 0
#   quiz.sh post-record         (HEAD_SHA, DIGEST, GH_TOKEN) -> posts `quiz / record`; never fails the run
#   quiz.sh read                (BODY_PATH, KEY, REPO, PR, APP_LOGIN) -> the verified and recorded state, or {"status": "absent"|"invalid"}
#   quiz.sh plan                (EVENT_ACTION, LABEL, DRAFT, LEVEL, RISK, STATE, SUBSTANTIVE) -> action
#   quiz.sh render              (SEALED_PATH, STATE, ...) -> a new quiz: state and body
#   quiz.sh seal-key            (KEY, REPO, PR, RUN_ID) -> the public key the questions are sealed to
#   quiz.sh seal                (QUESTIONS_PATH, SEAL_KEY, SEALED_PATH) -> the questions, sealed; the clear file is deleted
#   quiz.sh stale               (STATE, REASON, BODY_PATH) -> the quiz marked for new questions
#   quiz.sh grade               (COMMENT_ID | COMMENT_NODE_ID, AUTHOR, PROPERTIES, ...) -> the comment graded from its history
#
# Outputs go to $GITHUB_OUTPUT. The correct letters are never printed.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TASKS="$HERE/../task-list/tasks.sh"
CHECKLIST="$HERE/../task-list/checklist.sh"
TMP_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
LETTERS=(a b c d)
ATTEMPTS=2

out() { printf '%s=%s\n' "$1" "$2" >> "${GITHUB_OUTPUT:-/dev/null}"; }
# A multi-line or JSON value, under a delimiter no value can contain.
out_block() {
  local d; d="EOF_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  printf '%s<<%s\n%s\n%s\n' "$1" "$d" "$2" "$d" >> "${GITHUB_OUTPUT:-/dev/null}"
}

sha256_hex() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi
}
# Bytes from hex, with builtins only, so no value reaches a command line.
hex_bytes() {
  local h="$1" esc='' i
  for ((i = 0; i < ${#h}; i += 2)); do esc+="\\x${h:i:2}"; done
  # shellcheck disable=SC2059  # the escapes are the format, on purpose
  printf "$esc"
}
# HMAC-SHA256 (RFC 2104) over SHA-256 alone. The key is read from KEY and
# reaches sha256sum only on a pipe, never as an argument a process list shows.
# The padded keys are computed once per process (hmac_pads, called before any
# subshell) and every MAC reuses them.
HMAC_IK='' HMAC_OK=''
hmac_pads() {
  local k i b x
  [ -z "$HMAC_IK" ] || return 0
  [ -n "${KEY:-}" ] || { echo "::error::quiz: no key (PR_QUIZ_KEY)" >&2; return 1; }
  k=$(printf '%s' "$KEY" | od -An -v -tx1 | tr -d ' \n')
  [ "${#k}" -le 128 ] || k=$(printf '%s' "$KEY" | sha256_hex)
  while [ "${#k}" -lt 128 ]; do k+='0'; done
  for ((i = 0; i < 128; i += 2)); do
    b=$((16#${k:i:2}))
    printf -v x '%02x' $((b ^ 0x36)); HMAC_IK+=$x
    printf -v x '%02x' $((b ^ 0x5c)); HMAC_OK+=$x
  done
}
hmac() {
  local inner
  hmac_pads || return 1
  inner=$({ hex_bytes "$HMAC_IK"; printf '%s' "$1"; } | sha256_hex)
  { hex_bytes "$HMAC_OK"; hex_bytes "$inner"; } | sha256_hex
}

rand_hex() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }
rand_below() { echo $(( $(od -An -N2 -tu2 /dev/urandom | tr -d ' ') % $1 )); }
rank() { case "$1" in L0) echo 0 ;; L1) echo 1 ;; L2) echo 2 ;; L3) echo 3 ;; *) echo -1 ;; esac; }

count() {
  local level="$1" risk; risk=$(printf '%s' "${2:-}" | tr '[:upper:]' '[:lower:]')
  case "$level" in
    L2) echo 3 ;;
    L3) [ "$risk" = critical ] && echo 7 || echo 5 ;;
    *)  echo 0 ;;
  esac
}

sign() { hmac "quiz-state/1|$1"; }
digest() { sign "$1" | cut -c1-32; }
# Whether STATE is the one the newest record names. No RECORD: not checked.
recorded() { [ -z "${RECORD:-}" ] || [ "$(digest "$1")" = "$RECORD" ]; }
verified() { local s; s=$(jq -r '.status // "absent"' <<<"$1"); [ "$s" != absent ] && [ "$s" != invalid ]; }

# find_record BODY_FILE: the newest `quiz / record` status the App posted on
# the head the body names: its digest, none, or unknown. The head is read from
# the body unverified: it only chooses which commit to look at, and the digest
# is what has to match.
find_record() {
  : "${REPO:?}"
  local h more d
  [ -n "${APP_LOGIN:-}" ] || { echo unknown; return 0; }
  h=$(tr -d '\r' < "$1" | sed -n 's/^<!-- quiz-state: \(.*\) -->$/\1/p' | sed -n 1p | jq -r '.head // ""' 2>/dev/null || true)
  [[ "$h" =~ ^[0-9a-f]{40}$ ]] || { echo none; return 0; }
  # Newest first, so the first page holds the newest record unless a hundred
  # statuses were posted after it; only a full first page sends for the rest.
  local page n=0
  for more in '' --paginate; do
    # shellcheck disable=SC2086 # empty or one flag
    if ! page=$(gh api "/repos/$REPO/commits/$h/statuses?per_page=100" $more 2>/dev/null | jq -cs 'add // []'); then
      echo "::warning title=Quiz record not read::the statuses of ${h:0:7} could not be read." >&2; echo unknown; return 0
    fi
    # shellcheck disable=SC2016
    d=$(jq -r --arg app "$APP_LOGIN" '[.[] | select(.context == "quiz / record" and .creator.login == $app
                                         and ((.description // "") | test("^[0-9a-f]{32}$")))] | max_by(.id) | .description // "none"' <<<"$page")
    n=$(jq length <<<"$page")
    [ "$d" = none ] && [ -z "$more" ] && [ "$n" -ge 100 ] || break
  done
  echo "$d"
}
# read: the body's state, verified, and with the App's login also checked
# against the record, read once more after RECORD_WAIT on a mismatch: the run
# a write starts can come before that write's record.
read_recorded() {
  : "${BODY_PATH:?}"
  local s tries=2
  s=$(read_state < "$BODY_PATH")
  if verified "$s" && [ -z "${RECORD:-}" ] && [ -n "${APP_LOGIN:-}" ]; then
    while RECORD=$(find_record "$BODY_PATH"); ! recorded "$s" && [ "$tries" -gt 1 ]; do
      tries=$((tries - 1)); sleep "${RECORD_WAIT:-15}"
    done
  fi
  if verified "$s" && ! recorded "$s"; then
    echo "::warning title=Quiz not the recorded one::the quiz comment's state is not the newest the App recorded (${RECORD:-}), so it counts as invalid."
    s='{"status":"invalid"}'
  fi
  out_block state "$s"; out status "$(jq -r .status <<<"$s")"; jq -c '{status, level, gen, attempt}' <<<"$s"
}

# post-record: the record for a body just written, on the head its state
# names. Posted after the body, so a record never names a body that is not
# there; a read between the two reads it again.
post_record() {
  : "${REPO:?}"
  if ! [[ "${HEAD_SHA:-}" =~ ^[0-9a-f]{40}$ && "${DIGEST:-}" =~ ^[0-9a-f]{32}$ ]]; then
    echo "::warning title=Quiz record not posted::no head or digest to record."; return 0
  fi
  if gh api -X POST "/repos/$REPO/statuses/$HEAD_SHA" -f state=success -f context='quiz / record' \
       -f description="$DIGEST" --silent; then
    echo "quiz record: ${DIGEST:0:12} on ${HEAD_SHA:0:7}"
  else
    echo "::warning title=Quiz record not posted::the App needs Commit statuses: write. Until a record names this body, the quiz reads as invalid."
  fi
}

# read_state < BODY: the state in it, verified: {"status":"absent"} without
# one, {"status":"invalid"} when its signature does not match or it is
# another pull request's.
read_state() {
  local body json sig pr
  body=$(tr -d '\r')
  json=$(sed -n 's/^<!-- quiz-state: \(.*\) -->$/\1/p' <<<"$body" | sed -n 1p)
  sig=$(sed -n 's/^<!-- quiz-sig: \([0-9a-f]*\) -->$/\1/p' <<<"$body" | sed -n 1p)
  if [ -z "$json" ]; then echo '{"status":"absent"}'; return; fi
  json=$(jq -cS . <<<"$json" 2>/dev/null) || { echo '{"status":"invalid"}'; return; }
  pr=$(jq -r '.pr // ""' <<<"$json")
  if [ "$sig" != "$(sign "$json")" ] || [ "$pr" != "${REPO:-}#${PR:-}" ]; then echo '{"status":"invalid"}'; return; fi
  printf '%s\n' "$json"
}

# Text a model wrote, made safe for one line of Markdown: no line breaks, no
# HTML comment that could forge a marker, no mention that pings anyone.
CLEAN='def clean: tostring | gsub("[\\r\\n\\t]+"; " ") | gsub("<!--|-->"; "")
  | gsub("@(?<w>[A-Za-z0-9])"; "@\u200b\(.w)") | gsub("^\\s+|\\s+$"; "") | .[:400];'

# render_body STATE [NOTES] [TICKS]: the comment body for STATE. NOTES is a
# JSON array of lines; TICKS the option boxes to show ticked while the quiz is
# open ({"q1-b": true}), so a run that writes keeps a reviewer's work.
render_body() {
  local state="$1" notes="${2:-[]}" ticks="${3:-}" sig
  [ -n "$ticks" ] || ticks='{}'
  sig=$(sign "$state")
  # shellcheck disable=SC2016
  jq -r --arg sig "$sig" --argjson notes "$notes" --argjson t "$ticks" --arg org "${REPO%%/*}" '
    def letters: ["a","b","c","d"];
    # A straight quote as an entity: Markdown shows the same character, and
    # the raw body never spells "status":"..." outside the state line, which
    # workflow filters match on.
    def quot: gsub("\""; "&quot;");
    def when: (. // "") | sub("T"; " ") | .[0:16] + " UTC";
    def by: (.answered_by // []) | map("@" + .) | join(", ");
    def who: (.team // "") as $tm
      | if $tm == "" then "a reviewer who is not the author"
        elif $tm == "?" then "a member of the review team (which could not be read, so no one submits yet)"
        else "a member of @\($org)/\($tm) who is not the author" end;
    def answers: .answers as $a | .questions | to_entries[] | .key as $i | .value as $q
      | "**\($i + 1).** \($q.q | quot)",
        "Answered: \(if $a[$q.qid] then $q.options[letters | index($a[$q.qid])] | quot else "_nothing_" end)", "";
    "### Review quiz · \(.level) · \(.n) \(if .n == 1 then "question" else "questions" end)",
    "",
    (if .status == "open" then
       "For \(who): tick one option per question, then tick **Submit answers**. Whoever ticks Submit hands in the answers as they stand, and each submit is one attempt. The quiz says pass or fail, never which answer was wrong.",
       "", "Attempt \(.attempt) of \(.attempts).", "",
       (.questions | to_entries[] | .key as $i | .value as $q
        | "**\($i + 1).** \($q.q | quot)",
          ($q.options | to_entries[] | letters[.key] as $l
           | "- [\(if $t["\($q.qid)-\($l)"] then "x" else " " end)] \(.value | quot) <!-- item:\($q.qid)-\($l) -->"),
          ""),
       "- [ ] Submit answers <!-- item:submit -->", ""
     elif .status == "failed" then
       "**Attempt \(.attempt) of \(.attempts) did not pass**, submitted by \(by) on \(.at | when). Not every answer was right; which ones is not shown.", "",
       answers,
       "- [ ] Try again <!-- item:retry -->", ""
     elif .status == "passed" then
       "**Passed** on attempt \(.attempt), submitted by \(by) on \(.at | when). The answers stand until the change is substantive or the level rises.", "",
       answers
     elif .status == "regenerating" and (.outdated // "") != "" then
       "**Outdated** for \(.outdated[:7]): \(.reason). New questions come with the next ready for review, review request, `agent:quiz` or smoke report. Nothing to answer until then.", ""
     elif .status == "regenerating" then
       "**New questions are being written**: \(.reason). Nothing to answer until they arrive.", ""
     elif .status == "walkthrough" then
       "**A walkthrough instead**: \(if (.reason // "") != "" then .reason else "both quizzes failed" end). The author takes a reviewer through the change, and that reviewer, \(who), ticks the box when it is done.", "",
       "- [ ] Walkthrough done: the author took me through the change <!-- item:walkthrough -->", ""
     elif .status == "walkthrough-done" then
       "**Walkthrough done**, confirmed by \(by) on \(.at | when).", ""
     else empty end),
    (if $notes == [] then empty else ($notes[], "") end),
    "<sub>For \(.head[:7]) · generation \(.gen)</sub>",
    "<!-- quiz-state: \(tojson) -->",
    "<!-- quiz-sig: \($sig) -->"' <<<"$state"
}

# emit STATE [NOTES] [TICKS] [CURRENT]: write body-path, state, status, head,
# digest, and changed: whether the body differs from CURRENT (the comment as
# it is now; none means it does). A write is skipped when the comment changed
# since CURRENT was read: the run for that edit is queued and writes instead.
emit() {
  local state="$1" notes="${2:-[]}" ticks="${3:-}" current="${4-}" path live changed=true
  path=$(mktemp "$TMP_ROOT/quiz-body.XXXXXX")
  render_body "$state" "$notes" "$ticks" > "$path"
  if [ -n "${4+x}" ]; then
    if [ "$("$CHECKLIST" canon < "$path")" = "$(printf '%s\n' "$current" | "$CHECKLIST" canon)" ]; then changed=false
    elif [ -n "${COMMENT_ID:-}" ] && live=$(gh api "/repos/$REPO/issues/comments/$COMMENT_ID" --jq .body 2>/dev/null) \
         && [ "$(printf '%s\n' "$live" | "$CHECKLIST" canon)" != "$(printf '%s\n' "$current" | "$CHECKLIST" canon)" ]; then
      echo "the comment was edited while this run graded it; the run for that edit writes it"; changed=false
    fi
  fi
  out body-path "$path"
  out_block state "$state"
  out status "$(jq -r .status <<<"$state")"
  # The record the caller posts with the body: the head the state names, and
  # the digest of the state.
  out head "$(jq -r '.head // ""' <<<"$state")"
  out digest "$(digest "$state")"
  out changed "$changed"
}

# plan: what this event asks of the quiz. A model runs only on generate, and
# never for a push or an edit.
#   generate   write questions now: ready for review, opened ready, a review
#              request, or the request label
#   stale      a push or an edit made them stale: mark the quiz outdated and
#              wait for one of those events, so a run of pushes costs no model
#   none       nothing, with a reason
plan() {
  local n state status level_was reason='' rose=false action
  n=$(count "${LEVEL:-}" "${RISK:-}")
  state="${STATE:-}"; [ -n "$state" ] || state='{"status":"absent"}'
  status=$(jq -r '.status // "absent"' <<<"$state")
  level_was=$(jq -r '.level // ""' <<<"$state")
  [ "$(rank "${LEVEL:-}")" -gt "$(rank "$level_was")" ] && [ "$status" != absent ] && [ "$status" != invalid ] && rose=true
  action=none
  if [ "$n" -eq 0 ]; then
    reason="no quiz at ${LEVEL:-an unknown level}"
  else
    case "${EVENT_ACTION:-}" in
      ready_for_review|opened|reopened|review_requested|labeled)
        if [ "${EVENT_ACTION}" = labeled ] && [ "${LABEL:-}" != agent:quiz ]; then
          reason="another label"
        elif [ "${DRAFT:-false}" = true ] && [ "${EVENT_ACTION}" != labeled ]; then
          reason="a draft"
        elif [ "$status" = absent ] || [ "$status" = invalid ] || [ "$status" = regenerating ] || [ "$rose" = true ]; then
          action=generate; reason="the quiz is $status"; [ "$rose" = false ] || reason="the level rose to $LEVEL"
        elif [ "${EVENT_ACTION}" = ready_for_review ] && [ "${SUBSTANTIVE:-false}" = true ]; then
          # A draft's pushes run no plan, so none of them marked it stale.
          action=generate; reason="the change since the questions is substantive"
        else
          reason="a quiz is already $status at $level_was"
        fi ;;
      synchronize|edited)
        if [ "$status" = absent ] || [ "$status" = invalid ] || [ "$status" = regenerating ]; then
          reason="nothing to make stale"
        elif [ "$rose" = true ]; then
          action=stale; reason="the level rose to $LEVEL"
        elif [ "${SUBSTANTIVE:-false}" = true ]; then
          action=stale; reason="the change since the questions is substantive"
        else
          reason="the change since the questions is not substantive"
        fi ;;
      *) reason="not an event the quiz acts on" ;;
    esac
  fi
  out action "$action"; out count "$n"; out reason "$reason"
  echo "quiz: $action ($reason)"
}

# render: a new quiz from the model's questions. QUESTIONS_PATH is
# {"questions": [{"q", "correct", "wrong": [3]}]}; it is read once and the
# caller deletes it. STATE (the previous one, verified, may be empty) carries the counters.
render() {
  : "${SEALED_PATH:?}" "${REPO:?}" "${PR:?}" "${LEVEL:?}" "${HEAD_SHA:?}"
  local n prev qs i q correct pos letter nonce mac opts state gen failregen w j t
  n="${COUNT:-$(count "$LEVEL" "${RISK:-}")}"
  [ "$n" -gt 0 ] || { echo "::error::quiz: no questions at $LEVEL"; exit 1; }
  prev="${STATE:-}"; [ -n "$prev" ] || prev='{}'
  # Opened into a pipe, so the answers are never in a file here.
  if ! t=$(SEAL_CONTEXT="$(seal_context)" node "$HERE/seal.cjs" open "$SEALED_PATH"); then
    out ok false; out why "the model's job handed no readable questions on"; echo "quiz: nothing to read"; return 0
  fi
  # The model's file, validated: enough questions, each with one right and
  # three distinct wrong options, all cleaned to one safe line.
  qs=$(jq -c "$CLEAN"'[(.questions // [])[] | select(type == "object")
               | {q: (.q // "" | clean), correct: (.correct // "" | clean), wrong: ((.wrong // []) | map(clean) | map(select(length > 0)))}
               | select((.q | length) > 0 and (.correct | length) > 0 and (.wrong | length) >= 3)]' <<<"$t" 2>/dev/null) || qs='[]'
  if [ "$(jq length <<<"$qs")" -lt "$n" ]; then
    out ok false; out why "the model wrote $(jq length <<<"$qs") usable question(s), $n needed"
    echo "quiz: too few usable questions"; return 0
  fi
  local items='[]'
  for ((i = 0; i < n; i++)); do
    q=$(jq -r ".[$i].q" <<<"$qs")
    correct=$(jq -r ".[$i].correct" <<<"$qs")
    mapfile -t w < <(jq -r ".[$i].wrong[:3][]" <<<"$qs")
    # Fisher-Yates over the wrong ones, then the right one at a random place.
    for ((j = 2; j > 0; j--)); do t=$(rand_below $((j + 1))); local x="${w[j]}"; w[j]="${w[t]}"; w[t]="$x"; done
    pos=$(rand_below 4)
    opts=$(jq -cn --arg c "$correct" --argjson p "$pos" --arg w0 "${w[0]}" --arg w1 "${w[1]}" --arg w2 "${w[2]}" \
             '[$w0, $w1, $w2] | .[:$p] + [$c] + .[$p:]')
    if [ "$(jq 'unique | length' <<<"$opts")" -ne 4 ]; then
      out ok false; out why "question $((i + 1)) has options that repeat"; echo "quiz: repeated options"; return 0
    fi
    letter="${LETTERS[$pos]}"; nonce=$(rand_hex 16)
    mac=$(hmac "$REPO#$PR|q$((i + 1))|$letter|$nonce")
    items=$(jq -c --arg qid "q$((i + 1))" --arg q "$q" --argjson o "$opts" --arg nonce "$nonce" --arg mac "$mac" \
              '. + [{qid: $qid, q: $q, options: $o, nonce: $nonce, mac: $mac}]' <<<"$items")
  done
  letter=''; correct=''
  gen=$(( $(jq -r '.gen // 0' <<<"$prev") + 1 ))
  failregen=$(jq -r '.failregen // 0' <<<"$prev")
  [ "$(jq -r '.reason // ""' <<<"$prev")" != "both attempts failed" ] || failregen=$((failregen + 1))
  state=$(jq -cS -n --arg pr "$REPO#$PR" --arg level "$LEVEL" --argjson n "$n" --argjson gen "$gen" \
            --argjson failregen "$failregen" --arg head "$HEAD_SHA" --arg tree "${TREE:-}" --argjson size "${SIZE:-0}" \
            --arg team "${TEAM:-}" --argjson attempts "$ATTEMPTS" --argjson qs "$items" --argjson prev "$prev" \
            '{v: 1, pr: $pr, level: $level, n: $n, gen: $gen, attempt: 1, attempts: $attempts, failregen: $failregen,
              status: "open", reason: "", head: $head, tree: $tree, size: $size, team: $team,
              questions: $qs, answers: {}, answered_by: [], history: ($prev.history // [])}')
  out ok true; out why ''
  emit "$state"
  echo "quiz: generation $gen, $n questions"
}

# The questions travel sealed for one run: see seal.cjs.
seal_context() { printf '%s' "${REPO:?}#${PR:?}|${RUN_ID:?}"; }
seal_key() {
  local k
  k=$(SEAL_CONTEXT="$(seal_context)" node "$HERE/seal.cjs" key)
  out seal-key "$k"
  out at "$(date +%s)"
}
# In the job that ran the model. Without a questions file nothing is handed on,
# which render reports.
seal() {
  : "${QUESTIONS_PATH:?}" "${SEAL_KEY:?}" "${SEALED_PATH:?}"
  mkdir -p "$(dirname "$SEALED_PATH")"; rm -f "$SEALED_PATH"
  [ -s "$QUESTIONS_PATH" ] || { echo "quiz: no questions file"; return 0; }
  if SEAL_TO="$SEAL_KEY" node "$HERE/seal.cjs" seal "$QUESTIONS_PATH" "$SEALED_PATH"; then echo "quiz: questions sealed"; fi
  rm -f "$QUESTIONS_PATH"
}

# stale: the quiz is outdated for HEAD_SHA, for REASON, and waits for an
# event that asks for new questions.
stale() {
  : "${STATE:?}" "${REASON:?}"
  local now=''
  [ -z "${BODY_PATH:-}" ] || [ ! -s "$BODY_PATH" ] || now=$(cat "$BODY_PATH")
  emit "$(jq -cS --arg r "$REASON" --arg sha "${HEAD_SHA:-}" \
    '.status = "regenerating" | .reason = $r | .outdated = $sha | .answers = {} | .answered_by = []' <<<"$STATE")" '[]' '' "$now"
}

# A grade that writes nothing, and why.
untouched() { # STATUS WHY
  out changed false; out status "$1"; out result none; out regenerate false
  echo "::warning title=Quiz not graded::$2, so nothing was graded or written."
}

# grade: the comment, from its edit history. env COMMENT_ID or
# COMMENT_NODE_ID, REPO, PR, KEY, AUTHOR, APP_SLUG (or APP_LOGIN), MEMBERS
# (app-token's), and PROPERTIES or TEAM for the review team (checklist.sh team).
grade() {
  : "${REPO:?}" "${PR:?}"
  # The comment counts only when the App wrote it: any workflow can post the
  # marker as github-actions[bot].
  APP_SLUG="${APP_SLUG:-${APP_LOGIN%\[bot\]}}"; export APP_SLUG
  local hist why current state status g act by bot at reason notes='[]' ticks result=none regenerate=false now
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if ! hist=$("$CHECKLIST" history 2>/dev/null); then untouched invalid "the comment's edit history could not be read"; return 0; fi
  why=$(jq -r .why <<<"$hist"); current=$(jq -r .current <<<"$hist")
  case "$why" in
    '') ;;
    # The history no longer reaches the App's last version, so no submit in
    # it can be attributed, and no later run could either. The questions are
    # still the App's when the body's state verifies. A quiz still waiting for
    # answers gets a reviewer's walkthrough in its place; one already settled
    # (passed, a walkthrough, new questions on the way) is written back as it
    # is, which puts an App version back in the history.
    "no version by the App"*|"the App's newest version was deleted"*)
      state=$(read_state <<<"$current")
      verified "$state" || { untouched invalid "$why, and the comment's state does not verify"; return 0; }
      if ! jq -e '.status | IN("open", "failed")' >/dev/null <<<"$state"; then
        emit "$state" '[]' '' "$current"; out result none; out regenerate false
        echo "quiz: $why; $(jq -r .status <<<"$state") is kept"; return 0
      fi
      state=$(jq -cS --arg at "$now" '.status = "walkthrough" | .reason = "the edit history no longer reaches the quiz'"'"'s last version"
                | .answers = {} | .answered_by = [] | .history += [{gen: .gen, attempt: .attempt, result: "replaced", by: "", at: $at}]' <<<"$state")
      emit "$state" '[]' '' "$current"; out result none; out regenerate false
      echo "::warning title=Quiz replaced::$why, so a walkthrough takes the quiz's place."; return 0 ;;
    *) untouched invalid "$why"; return 0 ;;
  esac
  state=$(jq -r .base <<<"$hist" | read_state)
  verified "$state" || { untouched invalid "the App's last version of the quiz does not verify (was PR_QUIZ_KEY changed?)"; return 0; }
  status=$(jq -r .status <<<"$state")

  # Every version's boxes in one pass, then the box this status waits for and
  # the last edit that ticked it, as checklist.sh grades a submit. Only boxes
  # the baseline rendered count; the option boxes now are kept on a rewrite.
  # shellcheck disable=SC2016
  g=$(jq -c --argjson p "$(jq -c '[.base, .current] + [.later[].body]' <<<"$hist" | "$TASKS" parse-many)" \
            --arg status "$status" '
    $p[0] as $bb | $p[1] as $cb
    | [.later | to_entries[] | .value + {deleted: (.value.body == null), boxes: $p[.key + 2]} | del(.body)] as $L
    | def ticked($b; $x): ($b[$x].checked // false);
      def flip($x): [range(0; $L | length) as $i
                     | select(ticked($L[$i].boxes; $x) and (ticked(if $i == 0 then $bb else $L[$i - 1].boxes end; $x) | not))
                     | $i] | last;
      def opts($b): [$bb | keys[] | select(test("^q[0-9]+-[a-d]$")) | select(ticked($b; .))];
    ({open: "submit", failed: "retry", walkthrough: "walkthrough"}[$status] // "") as $box
    | {box: $box, ticks: (opts($cb) | map({key: ., value: true}) | from_entries)}
      + if $box != "" and $bb[$box] and ticked($cb; $box) then
          flip($box) as $i
          | if ($L | any(.deleted)) or $i == null or $L[$i].by == "" then {act: "unconfirmed"}
            else {act: $box, by: $L[$i].by, bot: $L[$i].bot, at: $L[$i].at, snap: opts($L[$i].boxes)} end
        else {act: "none"} end' <<<"$hist")
  act=$(jq -r .act <<<"$g"); by=$(jq -r '.by // ""' <<<"$g"); bot=$(jq -r '.bot // false' <<<"$g"); at=$(jq -r '.at // ""' <<<"$g")
  ticks=$(jq -c .ticks <<<"$g")
  [ -n "$at" ] || at="$now"

  # A submit and a walkthrough are held to the reviewer's rule.
  reason=''
  case "$act" in
    submit|walkthrough)
      if [ "$bot" = true ]; then reason="a bot does not answer"
      elif [ "$(tr '[:upper:]' '[:lower:]' <<<"$by")" = "$(tr '[:upper:]' '[:lower:]' <<<"${AUTHOR:-}")" ]; then
        reason="the author does not answer the quiz on their own pull request"
      else
        [ -n "${TEAM:-}" ] || { TEAM=$("$CHECKLIST" team); export TEAM; }
        # As the checklist's reviewer section: write access stands in for the
        # team while the token cannot read it.
        case "$TEAM" in
          '')  REVIEWERS=anyone ;;
          '?') REVIEWERS=nobody ;;
          *)   REVIEWERS=team; [ "${MEMBERS:-}" != false ] || REVIEWERS=writers ;;
        esac
        reason=$(AUTHOR="${AUTHOR:-}" REVIEWERS="$REVIEWERS" "$CHECKLIST" may reviewer "$by" false)
        reason="${reason#\~write}"
      fi ;;
  esac

  case "$act" in
    none)
      emit "$state" '[]' "$ticks" "$current"; echo "quiz: $status, nothing to grade" ;;
    unconfirmed)
      notes=$(jq -cn --arg b "$(jq -r .box <<<"$g")" '["> Undone: the \({submit: "Submit", retry: "Try again", walkthrough: "Walkthrough done"}[$b]) tick, because the edit history does not say who ticked it. Tick it again."]')
      emit "$state" "$notes" "$ticks" "$current"; echo "quiz: a tick with no editor, undone" ;;
    retry)
      if [ "$bot" = true ]; then emit "$state" '[]' '' "$current"; echo "quiz: a bot's Try again, undone"
      else
        state=$(jq -cS '.status = "open" | .attempt += 1 | .answers = {} | .answered_by = [] | del(.at)' <<<"$state")
        emit "$state" '[]' '' "$current"; echo "quiz: attempt $(jq .attempt <<<"$state") opened by $by"
      fi ;;
    walkthrough)
      if [ -n "$reason" ]; then
        notes=$(jq -cn --arg b "$by" --arg r "$reason" '["> Undone: @\($b)'"'"'s walkthrough tick: \($r)."]')
        emit "$state" "$notes" '' "$current"; echo "quiz: walkthrough tick undone ($reason)"
      else
        state=$(jq -cS --arg by "$by" --arg at "$at" '.status = "walkthrough-done" | .answered_by = [$by] | .at = $at
                  | .history += [{gen: .gen, attempt: 0, result: "walkthrough", by: $by, at: $at}]' <<<"$state")
        emit "$state" '[]' '' "$current"; result=walkthrough; echo "quiz: walkthrough confirmed by $by"
      fi ;;
    submit)
      # One tick per question in the submitting edit, or the submit is undone
      # and costs no attempt.
      local answers missing
      # shellcheck disable=SC2016
      answers=$(jq -c --argjson snap "$(jq -c .snap <<<"$g")" '
        [.questions | to_entries[] | .key as $i | .value.qid as $q
         | {key: $q, n: ($i + 1), on: [$snap[] | select(startswith($q + "-")) | split("-")[1]]}]' <<<"$state")
      missing=$(jq -r '[.[] | select(.on | length != 1) | "question \(.n) has \(if .on == [] then "no answer" else "more than one" end)"] | join(", ")' <<<"$answers")
      [ -n "$reason" ] || [ -z "$missing" ] || reason="$missing. Each question needs exactly one tick"
      if [ -n "$reason" ]; then
        notes=$(jq -cn --arg b "$by" --arg r "$reason" '["> Undone: @\($b)'"'"'s submit: \($r)."]')
        emit "$state" "$notes" "$ticks" "$current"; echo "quiz: submit undone ($reason)"
      else
        local pass=true qid l nonce mac
        state=$(jq -cS --argjson a "$(jq -c 'map({key, value: .on[0]}) | from_entries' <<<"$answers")" '.answers = $a' <<<"$state")
        while IFS=$'\t' read -r qid l nonce mac; do
          [ "$(hmac "$REPO#$PR|$qid|$l|$nonce")" = "$mac" ] || pass=false
        done < <(jq -r '.answers as $a | .questions[] | [.qid, $a[.qid], .nonce, .mac] | @tsv' <<<"$state")
        result=$([ "$pass" = true ] && echo pass || echo fail)
        state=$(jq -cS --arg r "$result" --arg by "$by" --arg at "$at" '.answered_by = [$by] | .at = $at
                  | .history += [{gen: .gen, attempt: .attempt, result: $r, by: $by, at: $at}]' <<<"$state")
        if [ "$pass" = true ]; then state=$(jq -cS '.status = "passed"' <<<"$state")
        elif [ "$(jq .attempt <<<"$state")" -lt "$(jq .attempts <<<"$state")" ]; then state=$(jq -cS '.status = "failed"' <<<"$state")
        elif [ "$(jq '.failregen // 0' <<<"$state")" -lt 1 ]; then
          regenerate=true; state=$(jq -cS '.status = "regenerating" | .reason = "both attempts failed"' <<<"$state")
        else state=$(jq -cS '.status = "walkthrough" | .reason = "both quizzes failed"' <<<"$state")
        fi
        emit "$state" '[]' '' "$current"
        echo "quiz: submitted by $by, $result; now $(jq -r .status <<<"$state")"
      fi ;;
  esac
  out result "$result"; out regenerate "$regenerate"
}

# Once, here, so every MAC in a subshell below inherits the pads.
[ -z "${KEY:-}" ] || hmac_pads

case "${1:-}" in
  hmac)   hmac "${2?hmac needs a message}" ;;
  count)  count "${2:-}" "${3:-}" ;;
  read)   read_recorded ;;
  post-record) post_record ;;
  plan)   plan ;;
  render) render ;;
  seal-key) seal_key ;;
  seal)   seal ;;
  stale)  stale ;;
  grade)  grade ;;
  *) echo "usage: quiz.sh hmac|count|post-record|read|plan|render|stale|grade" >&2; exit 2 ;;
esac
