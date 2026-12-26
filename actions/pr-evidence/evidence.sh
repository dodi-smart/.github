#!/usr/bin/env bash
# The pull request's evidence, read from comments and combined into one status.
#
# Three kinds of evidence live in three places. A pull request artifact is a
# view: anyone with write access can overwrite one by number, so nothing here
# trusts its content. State lives in comments: the checklist and the quiz are
# task lists the org App keeps, and the smoke summary is the author's own
# comment, found by its marker AND its author. One status, `evidence / gate`,
# posted by the App, says whether the evidence the level asks for is there.
#
#   evidence.sh team        (PROPERTIES, REPO)   -> the review team's slug and @org/slug
#   evidence.sh state       (INDEX_PATH)         -> the state the pr-evidence comment carries, or {}
#   evidence.sh guide-state (STATE, HEAD_SHA, HEAD_TREE, LEVEL, SIZE, GUIDE_URL, GUIDE_MD_PATH) -> STATE with the guide recorded
#   evidence.sh comments    (REPO, PR, AUTHOR, APP_LOGIN) -> one listing, split by key
#   evidence.sh smoke       (SMOKE_PATH, HEAD_TREE, LEVEL, REPO, PR) -> the smoke result, judged
#   evidence.sh checklist   (CHECKLIST_RESULT)   -> {present, items, ticked, open, complete, roles}
#   evidence.sh checks      (REPO, HEAD_SHA, REQUIRED_CHECK) -> success | pending | failure | unknown
#   evidence.sh gate        (LEVEL, SMOKE, CHECKLIST, CHECKS, QUIZ, QUIZ_REQUIRED) -> state, description
#   evidence.sh substantive (REPO, FROM, TO, FROM_TREE, TO_TREE, FROM_SIZE, PR) -> true | false
#   evidence.sh size        (REPO, PR) -> changed lines outside tests and docs
#   evidence.sh guide-plan  (EVENT_ACTION, LABEL, LEVEL, GUIDE, HEAD_TREE, SUBSTANTIVE) -> action, asked
#   evidence.sh ask         (TEAM, STATE, PR_PATH, REPO, PR) -> whether to request the review team now
#   evidence.sh index       (...) -> the pr-evidence comment
#   evidence.sh splice      (INDEX_PATH, STATE, LEVEL, GUIDE_MD_PATH) -> that comment with a new guide
#   evidence.sh record      (...) -> the merge record, Markdown
#
# Every value goes to $GITHUB_OUTPUT as well as stdout, so test.sh runs each
# command alone.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECKLIST_SH="$HERE/../task-list/checklist.sh"
TMP_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
# Lines here do not count towards a substantive change: tests and docs.
# Matched against the lower-cased path; exported because awk -v would eat the
# backslashes.
export TESTS_DOCS='(^|/)(tests?|__tests__|specs?|e2e|testdata|fixtures|docs?)/|[._-](test|spec)\.[^/]+$|_test\.go$|tests?\.(kt|java|swift|cs)$|\.(md|mdx|rst|txt)$'
SUBSTANTIVE_LINES="${SUBSTANTIVE_LINES:-30}"

out() { printf '%s=%s\n' "$1" "$2" >> "${GITHUB_OUTPUT:-/dev/null}"; }
out_block() {
  local d; d="EOF_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  printf '%s<<%s\n%s\n%s\n' "$1" "$d" "$2" "$d" >> "${GITHUB_OUTPUT:-/dev/null}"
}
rank() { case "${1:-}" in L0) echo 0 ;; L1) echo 1 ;; L2) echo 2 ;; L3) echo 3 ;; *) echo -1 ;; esac; }

# team: the review team, by the rule pr-checklist and the quiz use
# (checklist.sh team): the `review_team` property's slug, empty when unset, `?`
# when it could not be read. Only a slug is mentioned and asked for review.
team() {
  local v
  v=$("$CHECKLIST_SH" team)
  out team "$v"
  if [ -n "$v" ] && [ "$v" != '?' ]; then out mention "@${REPO%%/*}/$v"; else out mention ''; fi
  echo "review team: ${v:-none}"
}

# state: the state the pr-evidence comment carries (the guide), or {} when
# there is none or it does not parse.
state() {
  local s=''
  [ -z "${INDEX_PATH:-}" ] || [ ! -s "$INDEX_PATH" ] \
    || s=$(sed -n 's/^<!-- evidence-state: \(.*\) -->$/\1/p' "$INDEX_PATH" | tail -n 1)
  s=$(jq -c 'if type == "object" then . else {} end' <<<"${s:-null}" 2>/dev/null || echo '{}')
  out_block state "$s"
  echo "$s"
}

# guide-state: STATE with the guide this run wrote recorded, so the next ready
# event does not ask again. A guide that was not written keeps the last one
# written, drops the request and records the head it failed for: the row says
# so, and guide-plan asks again on the next trigger.
guide-state() {
  local s="${STATE:-}"
  [ -n "$s" ] || s='{}'
  if { [ -n "${GUIDE_MD_PATH:-}" ] && [ -s "$GUIDE_MD_PATH" ]; } || [ -n "${GUIDE_URL:-}" ]; then
    s=$(jq -c --arg head "${HEAD_SHA:-}" --arg tree "${HEAD_TREE:-}" --arg level "${LEVEL:-}" \
              --argjson size "${SIZE:-0}" --arg url "${GUIDE_URL:-}" \
          '.guide = {head: $head, tree: $tree, level: $level, size: $size, url: $url}' <<<"$s")
  else
    s=$(jq -c --arg head "${HEAD_SHA:-}" '.guide = ((.guide // {}) | del(.asked) | .failed = $head)' <<<"$s")
  fi
  out_block state "$s"
  echo "$s"
}

# comments: list the pull request's comments once and keep the four this
# reads, with their ids, node ids, links and bodies. The App's own (checklist,
# quiz, index) by the App's login; the smoke
# summary by the pull request's author, because the author attests to it and
# a marker in anyone else's comment is a quote.
comments() {
  : "${REPO:?}" "${PR:?}" "${AUTHOR:?}"
  local all dir
  dir=$(mktemp -d "$TMP_ROOT/evidence-comments.XXXXXX")
  all="$dir/all.json"
  gh api "/repos/$REPO/issues/$PR/comments?per_page=100" --paginate | jq -s 'add // []' > "$all"
  pick() { # KEY WHO -> body to $dir/KEY.md, id and url as outputs
    local m="<!-- dodi-sticky: $1 -->" row
    # shellcheck disable=SC2016
    row=$(jq -c --arg m "$m" --arg who "$2" --arg app "${APP_LOGIN:-}" --arg author "$AUTHOR" '
      [.[] | select((.body // "") | contains($m))
           | select(if $who == "author" then ((.user.login | ascii_downcase) == ($author | ascii_downcase) and .user.type != "Bot")
                    elif $app != "" then .user.login == $app else .user.type == "Bot" end)]
      | first // empty | {id, node_id, url: .html_url, body}' "$all")
    if [ -n "$row" ]; then
      jq -r .body <<<"$row" | tr -d '\r' > "$dir/$1.md"
      out "$1-id" "$(jq -r .id <<<"$row")"; out "$1-node-id" "$(jq -r .node_id <<<"$row")"
      out "$1-url" "$(jq -r .url <<<"$row")"; out "$1-path" "$dir/$1.md"
    else
      out "$1-id" ''; out "$1-node-id" ''; out "$1-url" ''; out "$1-path" ''
    fi
  }
  pick smoke-summary author
  pick pr-checklist app
  pick pr-quiz app
  pick pr-evidence app
  rm -f "$all"
  echo "comments read: $(find "$dir" -name '*.md' | wc -l | tr -d ' ') of 4 found"
}

# smoke: the author's smoke result, judged against the head tree and level.
# The result is the JSON after `<!-- smoke-result -->`, in the first block
# fenced by a line that is exactly ```json and the next that is exactly ```.
# Its artifact link counts only as this pull request's own artifact page.
smoke() {
  local need json r
  need="S$(rank "${LEVEL:-}")"; [ "$(rank "${LEVEL:-}")" -ge 1 ] || need=''
  json=''
  if [ -n "${SMOKE_PATH:-}" ] && [ -s "$SMOKE_PATH" ]; then
    json=$(tr -d '\r' < "$SMOKE_PATH" | awk '
      $0 == "<!-- smoke-result -->" { seen = 1; next }
      seen && !on && $0 == "```json" { on = 1; next }
      on && $0 == "```" { exit }
      on { print }')
    json=$(jq -c 'if type == "object" then . else empty end' <<<"$json" 2>/dev/null || true)
  fi
  # shellcheck disable=SC2016
  # The author writes this comment, and its fields reach the index and the
  # merge record: each is cut to one short line with no HTML comment, so none
  # can add a line such as a forged evidence state.
  r=$(jq -cn --argjson s "${json:-null}" --arg tree "${HEAD_TREE:-}" --arg need "$need" --arg url "${SMOKE_URL:-}" \
             --arg repo "${REPO:-}" --arg pr "${PR:-}" '
    def rank: {"S1": 1, "S2": 2, "S3": 3}[.] // 0;
    def line: if type == "string" or type == "number" then tostring | gsub("[\\r\\n\\t]+"; " ") | gsub("<!--|-->"; "") | .[:200] else "" end;
    if $s == null then {present: false, ok: false, state: "missing", need: $need, url: $url}
    else ($s.tree // $s.tree_sha // "" | line) as $t | ($s.verdict // "" | line) as $v | ($s.level // "" | line) as $l
      | ($t != "" and $t == $tree) as $fresh
      | {present: true, fresh: $fresh, tree: $t, verdict: $v, level: $l, need: $need, url: $url,
         artifact: (($s.artifact | objects | .url) // "" | line | select(test("^https://github\\.com/" + ($repo | gsub("\\."; "\\.")) + "/pull/" + $pr + "/artifacts/[0-9]+$")) // ""),
         blockers: (($s.blockers // []) | if type == "array" then length else 0 end),
         state: (if ($fresh | not) then "stale" elif $v == "fail" or $v == "" then "fail"
                 elif ($l | rank) < ($need | rank) then "low" else "ok" end)}
      | .ok = (.state == "ok")
    end')
  out_block smoke "$r"
  jq -r '"smoke: \(.state)\(if .present then " (\(.level) \(.verdict), tree \(.tree[:7]))" else "" end)"' <<<"$r"
}

# checklist: pr-checklist's result (task-list's `result`), never the boxes in
# its comment, which anyone with write access can tick. checks-green is left
# out: the gate reads the required check itself, because no run fires when
# that check finishes, so the box lags the check. An empty list is not
# complete.
checklist() {
  local r
  if jq -e '.phase == "pre"' >/dev/null 2>&1 <<<"${CHECKLIST_RESULT:-}"; then
    r=$(jq -c '{present: true, items, ticked, roles: (.roles // {}),
                open: [.open[] | select(. != "checks-green")]}
               | .complete = (.open == [] and .items > 0)' <<<"$CHECKLIST_RESULT")
  else
    r='{"present":false,"items":0,"ticked":0,"open":[],"roles":{},"complete":false}'
  fi
  out_block checklist "$r"
  jq -r '"checklist: \(.ticked)/\(.items), open: \(.open | join(", ") | if . == "" then "none" else . end)"' <<<"$r"
}

# checks: REQUIRED_CHECK's latest run on the head, the run pr-checklist's
# checks-green item reads:
# success, pending (none yet, or not finished), failure (any other end), or
# unknown when it could not be read. An empty REQUIRED_CHECK is success.
checks() {
  local runs r=success
  if [ -n "${REQUIRED_CHECK:-}" ]; then
    : "${REPO:?}" "${HEAD_SHA:?}"
    if runs=$(gh api -X GET "/repos/$REPO/commits/$HEAD_SHA/check-runs" -f check_name="$REQUIRED_CHECK" -f filter=latest \
                --jq '[.check_runs[] | {status, conclusion}]' 2>/dev/null); then
      r=$(jq -r 'if length == 0 or any(.[]; .status != "completed") then "pending"
                 elif all(.[]; .conclusion == "success") then "success" else "failure" end' <<<"$runs")
    else
      r=unknown
    fi
  fi
  out checks "$r"
  echo "${REQUIRED_CHECK:-required check}: $r"
}

# Whether the quiz holds the merge: only with QUIZ_REQUIRED, and only at L3.
# gate decides with it and the index labels with it, so both say the same.
# shellcheck disable=SC2016
QUIZ_NEEDED='def quiz_needed($level; $qreq):
  $qreq == "true" and (({"L0": 0, "L1": 1, "L2": 2, "L3": 3}[$level] // -1) >= 3);'

# gate: the one status. Per level:
#   all     the required check green on the head: pending while it runs, so
#           the status says wait rather than fail
#   L0, L1  the checklist complete; at L1 a smoke result is shown, never required
#   L2, L3  also a smoke result on the head tree, at the level's depth (L2 S2,
#           L3 S3), whose verdict is not fail
#   quiz    required only when QUIZ_REQUIRED is true, and only at L3: passed,
#           or the walkthrough confirmed. At L2, or without QUIZ_REQUIRED, it
#           is shown as advisory.
gate() {
  local r
  # shellcheck disable=SC2016
  r=$(jq -cn --arg level "${LEVEL:-}" --argjson smoke "${SMOKE:-null}" --argjson cl "${CHECKLIST:-null}" \
             --arg checks "${CHECKS:-unknown}" --argjson quiz "${QUIZ:-null}" --arg qreq "${QUIZ_REQUIRED:-false}" "$QUIZ_NEEDED"'
    def rank: {"L0": 0, "L1": 1, "L2": 2, "L3": 3}[.] // -1;
    ($level | rank) as $r
    | ($smoke // {state: "missing", ok: false}) as $s
    | ($cl // {present: false, complete: false, open: []}) as $c
    | (($quiz // {}).status // "absent") as $q
    | ($q | IN("passed", "walkthrough-done")) as $qok
    | quiz_needed($level; $qreq) as $qneed
    | [ (if $r < 0 then "level unknown" else empty end),
        (if $checks == "success" or $checks == "pending" then empty else "checks \($checks)" end),
        (if ($c.present | not) then "checklist missing" elif ($c.complete | not) then "checklist open: \($c.open | join(", "))" else empty end),
        (if $r >= 2 and ($s.ok | not) then "smoke \($s.state)" else empty end),
        (if $qneed and ($qok | not) then "quiz \($q)" else empty end) ] as $block
    | {state: (if $block != [] then "failure" elif $checks == "pending" then "pending" else "success" end),
       blocking: ($block + (if $checks == "pending" then ["checks pending"] else [] end)),
       parts: {
         checks: $checks,
         smoke: (if $r < 1 then "n/a" else "\($s.state)\(if $r == 1 then " (advisory)" else "" end)" end),
         checklist: (if $c.present then "\($c.ticked)/\($c.items)" else "missing" end),
         quiz: (if $r < 2 then "n/a" else "\($q)\(if $qneed then "" else " (advisory)" end)" end)}}
    | .description = ("\($level): checks \(.parts.checks) · smoke \(.parts.smoke) · checklist \(.parts.checklist) · quiz \(.parts.quiz)" | .[:140])')
  out state "$(jq -r .state <<<"$r")"
  out description "$(jq -r .description <<<"$r")"
  out_block gate "$r"
  jq -r '"evidence / gate: \(.state): \(.description)\(if .blocking != [] then " (blocking: \(.blocking | join("; ")))" else "" end)"' <<<"$r"
}

# Sum the counts of "<changes>\t<path>" lines whose path is not a test or doc.
outside_tests_docs() { awk -F'\t' 'tolower($2) !~ ENVIRON["TESTS_DOCS"] { n += $1 } END { print n + 0 }'; }

# size: changed lines outside tests and docs, the measure a later push is
# compared with.
size() {
  : "${REPO:?}" "${PR:?}"
  gh api "/repos/$REPO/pulls/$PR/files?per_page=100" --paginate --jq '.[] | "\(.changes)\t\(.filename)"' \
    | outside_tests_docs
}

# substantive: whether the change from FROM to TO is more than
# SUBSTANTIVE_LINES lines outside tests and docs. The same tree is never
# substantive, so a squash keeps the evidence. When FROM is an ancestor of TO
# the compare is the change itself. After a rebase it is not, and the compare
# from the merge base would count the whole pull request, so the pull
# request's own size then is measured against FROM_SIZE instead.
substantive() {
  : "${REPO:?}" "${FROM:?}" "${TO:?}"
  local r status n cmp
  if [ -n "${FROM_TREE:-}" ] && [ "${FROM_TREE:-}" = "${TO_TREE:-}" ]; then r=false; n=0
  elif [ "$FROM" = "$TO" ]; then r=false; n=0
  else
    cmp=$(gh api "/repos/$REPO/compare/$FROM...$TO" --jq '{status, files: [.files[]? | "\(.changes)\t\(.filename)"]}' 2>/dev/null \
          || echo '{"status":"error","files":[]}')
    status=$(jq -r .status <<<"$cmp")
    case "$status" in
      identical) n=0 ;;
      ahead) n=$(jq -r '.files[]' <<<"$cmp" | outside_tests_docs) ;;
      *)
        # Diverged (a rebase) or unreadable: the size of the whole change, then
        # and now. Now is read only here, so an ordinary push costs one call.
        local to_size="${TO_SIZE:-}"
        [ -n "$to_size" ] || [ -z "${PR:-}" ] || to_size=$(size 2>/dev/null) || to_size=0
        n=$(( ${to_size:-0} - ${FROM_SIZE:-0} )); n=${n#-}
        [ "$status" != error ] || echo "::warning::the compare from ${FROM:0:7} could not be read; the change size decides." ;;
    esac
    [ "$n" -gt "$SUBSTANTIVE_LINES" ] && r=true || r=false
  fi
  out substantive "$r"; out lines "$n"
  echo "substantive: $r ($n line(s) outside tests and docs since ${FROM:0:7})"
}

# guide-plan: what this event asks of the review guide, from the state the
# index comment records rather than from the event alone, so a run GitHub
# dropped is made up by the next one. A model never starts from a push.
#   generate  the request label; no guide asked for yet; or an outdated guide
#             on a ready for review, a review request or a smoke report
#             (pr-ready ran again), when the change since it is substantive or
#             the level rose
#   none      nothing, with a reason; a push only leaves the guide outdated
# EVENT_ACTION is the event's kind: a pull request action, `smoke` for the
# smoke summary, `comment` for another comment, `checks` for a finished run.
guide-plan() {
  local g head_tree tree asked failed level_was rose=false action=none reason
  g="${GUIDE:-}"; [ -n "$g" ] || g='{}'
  head_tree="${HEAD_TREE:-}"
  tree=$(jq -r '.tree // ""' <<<"$g"); asked=$(jq -r '.asked // ""' <<<"$g"); failed=$(jq -r '.failed // ""' <<<"$g")
  level_was=$(jq -r '.level // ""' <<<"$g")
  [ -z "$level_was" ] || [ "$(rank "${LEVEL:-}")" -le "$(rank "$level_was")" ] || rose=true
  if [ "$(rank "${LEVEL:-}")" -lt 1 ]; then
    reason="no guide at ${LEVEL:-an unknown level}"
  elif [ "${EVENT_ACTION:-}" = labeled ]; then
    if [ "${LABEL:-}" = agent:evidence ]; then action=generate; reason="requested"; else reason="another label"; fi
  elif [ "${EVENT_ACTION:-}" = closed ]; then
    reason="merged"
  elif [ "${EVENT_ACTION:-}" = synchronize ] || [ "${EVENT_ACTION:-}" = edited ]; then
    if [ -z "$tree$asked" ]; then reason="no guide yet; the next event that is not a push asks for one"
    elif [ "$tree" = "$head_tree" ]; then reason="the guide is for this tree"
    else reason="the guide is outdated until a ready for review, a review request, agent:evidence or a smoke report"; fi
  elif [ -z "$tree$asked$failed" ]; then
    action=generate; reason="no guide yet"
  elif [ -n "$head_tree" ] && { [ "$tree" = "$head_tree" ] || [ "$asked" = "$head_tree" ]; } && [ "$rose" = false ]; then
    reason="a guide for this tree is written or asked for"
  else
    case "${EVENT_ACTION:-}" in
      # A failed guide waits here too: not every event, or one that keeps
      # failing would cost a model per check run.
      opened|reopened|ready_for_review|review_requested|smoke)
        if [ "$rose" = true ]; then action=generate; reason="the level rose to $LEVEL"
        elif [ -z "$tree" ]; then action=generate; reason="no guide written yet"
        elif [ "${SUBSTANTIVE:-false}" = true ]; then action=generate; reason="the guide is outdated"
        else reason="the change since the guide is not substantive"; fi ;;
      *) reason="the guide is outdated until a ready for review, a review request, agent:evidence or a smoke report" ;;
    esac
  fi
  out action "$action"; out reason "$reason"
  [ "$action" != generate ] || out asked "$head_tree"
  echo "guide: $action ($reason)"
}
# ask: whether to request the review team now, from state, so a dropped
# ready-for-review run is made up by the next one. Once per pull request: not
# when the index records the request, the team is already requested, or a
# person other than the author already reviewed (one read, and only then; an
# agent's review is not a person's).
# Outputs ask, and record: true when the index should note the team as asked.
ask() {
  local team="${TEAM:-}" st="${STATE:-}" n
  [ -n "$st" ] || st='{}'
  if [ -z "$team" ] || [ "$team" = '?' ]; then out ask false; out record false; echo "review team: none named"; return 0; fi
  if [ "$(jq -r '.requested // ""' <<<"$st")" = "$team" ]; then
    out ask false; out record true; echo "review team: $team was asked before"; return 0
  fi
  if jq -e --arg t "${team##*/}" '[.requested_teams[]?.slug] | index($t)' "${PR_PATH:?}" >/dev/null; then
    out ask false; out record true; echo "review team: $team is already requested"; return 0
  fi
  if n=$(gh api "/repos/${REPO:?}/pulls/${PR:?}/reviews?per_page=100" 2>/dev/null \
         | jq --arg a "$(jq -r .user.login "$PR_PATH")" '[.[] | select(.user.login != $a and .user.type != "Bot")] | length') \
     && [ "${n:-0}" -gt 0 ]; then
    out ask false; out record true; echo "review team: already reviewed"; return 0
  fi
  out ask true; out record false; echo "review team: ask $team"
}
# guide_text: the guide's Markdown as a comment may carry it, whole lines up to
# 40,000 characters, since a comment over GitHub's limit is refused and the
# index then never says the guide is written.
guide_text() {
  cut -c1-40000 "$GUIDE_MD_PATH" | awk '{ n += length($0) + 1 } n <= 40001' | sed 's/<!--/<!‐-/g'
}
# The review guide's row of the index, from the state alone: the index
# writes it and the guide job splices it, so both say the same.
# shellcheck disable=SC2016
GUIDE_ROW='def link($t; $u): if ($u // "") == "" then "" else "[\($t)](\($u))" end;
  def guide_row($st; $level):
    ($st.guide // {}) as $g | ($st.head // "") as $head
    | if ($level | test("^L[1-3]$") | not) then empty
      elif ($g.head // "") == "" then
        "| Review guide | \(if ($g.asked // "") != "" then "being written"
                           elif ($g.failed // "") != "" then "**could not be written** for \($g.failed[:7]): `agent:evidence` asks again, as does the next ready for review, review request or smoke report"
                           else "none yet" end) | |"
      else
        "| Review guide | for \($g.head[:7])\(if $g.head != $head and $head != "" then ", written before \($head[:7]): `agent:evidence` asks for a new one, and a substantive change gets one with the next ready for review, review request or smoke report" else "" end)\(if ($g.asked // "") == "" and ($g.failed // "") != "" then "; a new one **could not be written** for \($g.failed[:7])" else "" end) | \(link("artifact"; $g.url)) |"
      end;'
# index: the pr-evidence comment. Every link in one place, because an
# artifact is found only through the Artifacts tab and HTML opens as source
# until the reader clicks Preview. The guide's Markdown twin is kept between
# markers, and the state in a hidden line: the head it was written for, the
# review guide, the review team once asked, and the merge record's link.
index() {
  local state="${STATE:-}" now; [ -n "$state" ] || state='{}'
  # The guide's part comes from the comment as it is now, not as this job read
  # it at the start: the guide job splices its part in meanwhile.
  if [ -n "${INDEX_PATH:-}" ] && [ -s "$INDEX_PATH" ]; then
    now=$(sed -n 's/^<!-- evidence-state: \(.*\) -->$/\1/p' "$INDEX_PATH" | tail -n 1)
    state=$(jq -c --arg now "$now" '(try ($now | fromjson) catch null) as $n
      | if ($n | type) == "object" and $n.guide then .guide = $n.guide else . end' <<<"$state")
  fi
  local guide_md=''
  if [ -n "${GUIDE_MD_PATH:-}" ] && [ -s "$GUIDE_MD_PATH" ]; then
    guide_md=$(guide_text)
  elif [ -n "${INDEX_PATH:-}" ] && [ -s "$INDEX_PATH" ]; then
    guide_md=$(awk '$0 == "<!-- guide:end -->" { on = 0 } on { print } $0 == "<!-- guide:start -->" { on = 1 }' "$INDEX_PATH")
  fi
  # shellcheck disable=SC2016
  jq -rn --argjson st0 "$state" --arg level "${LEVEL:-}" --arg reasons "${REASONS:-}" --arg head "${HEAD_SHA:-}" \
         --argjson gate "${GATE:-null}" --argjson smoke "${SMOKE:-null}" --argjson cl "${CHECKLIST:-null}" \
         --argjson quiz "${QUIZ:-null}" --arg qreq "${QUIZ_REQUIRED:-false}" --arg mention "${MENTION:-}" \
         --arg cl_url "${CHECKLIST_URL:-}" --arg quiz_url "${QUIZ_URL:-}" --arg record "${RECORD_URL:-}" \
         --arg asked "${GUIDE_ASKED:-}" --arg requested "${REQUESTED:-}" \
         --arg md "$guide_md" --arg run "${RUN_URL:-}" "$QUIZ_NEEDED$GUIDE_ROW"'
    def ok($b): if $b then "✅" else "❌" end;
    ($st0 | .head = $head
      | if $asked != "" then .guide.asked = $asked else . end
      | if $requested != "" then .requested = $requested else . end
      | if $record != "" then .record = $record else . end) as $st
    | "### PR evidence · \($level) · updated for \($head[:7])",
      "",
      "\($level)\(if $reasons != "" then ": \($reasons)" else "" end)\(if $mention != "" then ". Review team: \($mention)." else "" end)",
      "",
      "Artifacts are read-only views of this pull request. Open them from the **Artifacts** tab, then click **Preview**: HTML opens as source until you do. An artifact never gates the merge; `evidence / gate` does, from the comments listed here.",
      "",
      "| Evidence | State | Links |",
      "|---|---|---|",
      (if $gate != null then "| `evidence / gate` | \(ok($gate.state == "success")) \($gate.description) | \(link("run"; $run)) |" else empty end),
      (if $smoke != null then
        "| Smoke report | \(if $smoke.present then "\($smoke.level) \($smoke.verdict), \(if $smoke.fresh then "on this tree" else "**outdated**: run the smoke test again" end)" else "none yet" end)\(if ($level == "L1") then " (advisory)" else "" end) | \([link("summary"; $smoke.url), link("artifact"; $smoke.artifact)] | map(select(. != "")) | join(" · ")) |"
       else empty end),
      guide_row($st; $level),
      (if $cl != null then "| Checklist | \(if $cl.present then "\($cl.ticked)/\($cl.items)\(if $cl.open != [] then ", open: \($cl.open | join(", "))" else "" end)\([($cl.roles // {}) | to_entries[] | select(.value.submitted) | "\(.key) by @\(.value.submitted_by)"] | if . == [] then "" else ", submitted: " + join(", ") end)" else "not written yet" end) | \(link("comment"; $cl_url)) |" else empty end),
      (if $quiz != null and ($quiz.status // "absent") != "absent" then
        "| Quiz | \(if $quiz.status == "regenerating" and ($quiz.outdated // "") != "" then "**outdated** for \($quiz.outdated[:7])" else $quiz.status end)\(if ($quiz.answered_by // []) != [] then " by \($quiz.answered_by | map("@" + .) | join(", "))" else "" end)\(if quiz_needed($level; $qreq) then "" else " (advisory)" end) | \(link("comment"; $quiz_url)) |"
       else empty end),
      (if ($st.record // "") != "" then "| Merge record | written at merge | \(link("artifact"; $st.record)) |" else empty end),
      "",
      (if $md != "" then
        "<details><summary>Review guide, as Markdown</summary>", "", "<!-- guide:start -->", $md, "<!-- guide:end -->", "", "</details>", ""
       else empty end),
      "<!-- evidence-state: \($st | tojson) -->"'
}
# splice: the index comment as it is now (INDEX_PATH, as sticky-comment reads
# it), with only the review guide changed: its row, its Markdown and the state
# (STATE, from guide-state). The guide job writes this rather than a table of
# its own, which would carry the evidence job's minutes-old gate and checklist.
splice() {
  local state="${STATE:-}" md=''
  [ -n "$state" ] || state='{}'
  if [ -n "${GUIDE_MD_PATH:-}" ] && [ -s "$GUIDE_MD_PATH" ]; then
    md=$(guide_text)
  fi
  local body=''
  if [ -n "${INDEX_PATH:-}" ] && [ -s "$INDEX_PATH" ]; then
    body=$(tr -d '\r' < "$INDEX_PATH")
  fi
  # shellcheck disable=SC2016
  jq -rn --arg body "$body" --argjson st "$state" --arg level "${LEVEL:-}" --arg md "$md" "$GUIDE_ROW"'
    ($body | split("\n")) as $L
    # sticky-comment reads back its marker and a blank line: not part of the body.
    | (if ($L[0] // "" | startswith("<!-- dodi-sticky:")) then $L[2:] else $L end) as $L
    | [guide_row($st; $level)] as $row
    | ($L | index("<details><summary>Review guide, as Markdown</summary>")) as $d
    # No new Markdown: the guide kept in the state keeps its own.
    | (if $d == null or $md == "" then $L
       else ($L[$d:] | index("</details>")) as $e
         | $L[:$d] + ($L[$d + $e + 1:] | if (.[0] // "x") == "" then .[1:] else . end) end) as $L
    | [$L[] | select(startswith("<!-- evidence-state:") | not)] as $L
    | ($L | map(startswith("| Review guide |")) | index(true)) as $g
    # The row takes the old one'"'"'s place, else goes after the smoke row or the header.
    | (if $g != null then $L[:$g] + $row + $L[$g + 1:]
       elif ($L | index("|---|---|---|")) != null then
         (($L | map(startswith("| Smoke report |")) | index(true)) // ($L | index("|---|---|---|"))) as $i
         | $L[:$i + 1] + $row + $L[$i + 1:]
       else $L end) as $L
    | ($L | if (.[-1] // "x") == "" then . else . + [""] end)
      + (if $md != "" then ["<details><summary>Review guide, as Markdown</summary>", "", "<!-- guide:start -->", $md, "<!-- guide:end -->", "", "</details>", ""] else [] end)
      + ["<!-- evidence-state: \($st | tojson) -->"]
    | .[]'
}
# record: the merge record, the frozen state at merge, Markdown. The
# checklist is its result (who submitted each section, and when), the
# verdicts are read through merge-gate's reader, the one that knows which
# status counts, unless the caller has them.
record() {
  local pr statuses
  pr=$(cat "${PR_PATH:?}")
  statuses="${STATUSES:-}"
  [ -n "$statuses" ] || statuses=$("$HERE/../merge-gate/statuses.sh" read "${REPO:?}" "$(jq -r .head.sha <<<"$pr")") || statuses=null
  # shellcheck disable=SC2016
  jq -rn --argjson pr "$pr" --argjson st "${STATE:-{\}}" --arg level "${LEVEL:-}" --arg reasons "${REASONS:-}" \
         --argjson cl "${CHECKLIST:-null}" --argjson quiz "${QUIZ:-null}" --argjson smoke "${SMOKE:-null}" \
         --argjson statuses "$statuses" --arg app "${APP_LOGIN:-}" --arg tree "${HEAD_TREE:-}" '
    def sha7: (. // "")[:7];
    def date: if . == null or . == "" then "" else (.[8:10] + "." + .[5:7] + "." + .[0:4]) end;
    "# Merge record · PR-\($pr.number)",
      "",
      "\($pr.title)",
      "",
      "Merged by @\($pr.merged_by.login // "?") on \($pr.merged_at | date) into `\($pr.base.ref)`.",
      "",
      "| | |", "|---|---|",
      "| Level | \($level)\(if $reasons != "" then ": \($reasons)" else "" end) |",
      "| Head | `\($pr.head.sha | sha7)`, tree `\($tree | sha7)` |",
      "| Base | `\($pr.base.sha | sha7)` |",
      "| Merge commit | `\($pr.merge_commit_sha | sha7)` |",
      "",
      "## Verdicts",
      "",
      (if $statuses == null then "The verdicts could not be read." else
       ([$statuses[] | select($app != "" and .creator == $app and .context != "quiz / record")] | group_by(.context) | map(max_by(.id))) as $v
       | if $v == [] then "None from the org App." else ($v[] | "- `\(.context)`: \(.state)") end end),
      "",
      "## Smoke test",
      "",
      (if $smoke == null or ($smoke.present | not) then "No smoke result."
       else "\($smoke.level) \($smoke.verdict), \(if $smoke.fresh then "on the merged tree" else "on an earlier tree, **not** the merged one" end), \($smoke.blockers) blocker(s).\(if $smoke.artifact != "" then " [Report](\($smoke.artifact))." else "" end)" end),
      "",
      "## Checklist before merge",
      "",
      (if $cl == null or ($cl.present | not) then "No checklist."
       else "\($cl.ticked) of \($cl.items) ticked\(if $cl.open != [] then "; open: \($cl.open | join(", "))" else "" end).",
            "",
            "| Section | Submitted by |", "|---|---|",
            (($cl.roles // {}) | to_entries[] | "| \(.key) | \(if .value.submitted then "@\(.value.submitted_by), \(.value.submitted_at | date)" else "_not submitted_" end) |")
       end),
      "",
      "## Quiz",
      "",
      (if $quiz == null or ($quiz.status // "absent") == "absent" then "No quiz."
       else "\($quiz.status), generation \($quiz.gen), attempt \($quiz.attempt) of \($quiz.attempts)\(if ($quiz.answered_by // []) != [] then ", by \($quiz.answered_by | map("@" + .) | join(", "))" else "" end).",
            "",
            ($quiz.history // [] | if . == [] then empty else (.[] | "- generation \(.gen), attempt \(.attempt): \(.result), by @\(.by), \(.at | date)") end)
       end)'
}

case "${1:-}" in
  team)        team ;;
  state)       state ;;
  guide-state) guide-state ;;
  comments)    comments ;;
  smoke)       smoke ;;
  checklist)   checklist ;;
  gate)        gate ;;
  checks)      checks ;;
  size)        n=$(size); out size "$n"; echo "$n" ;;
  substantive) substantive ;;
  guide-plan)  guide-plan ;;
  ask)         ask ;;
  index)       index ;;
  splice)      splice ;;
  record)      record ;;
  *) echo "usage: evidence.sh team|state|guide-state|comments|smoke|checklist|checks|gate|size|substantive|guide-plan|index|record" >&2; exit 2 ;;
esac
