#!/usr/bin/env bash
# The pull request checklist: which items a pull request gets, which of them a
# script can tick, and the comment that holds them, graded as it stands.
# Parsing a task list by item id is tasks.sh; this is the checklist on top.
#
#   checklist.sh build    -> the items for LEVEL and PHASE, as JSON
#   checklist.sh verify   -> {"<id>": true|false|null} for the automatic items
#   checklist.sh run      -> grade the comment and render it again, with the result
#   checklist.sh history  -> a comment's edit history cut at the App's newest version
#   checklist.sh team     -> the review team's slug from the `review_team` property
#   checklist.sh may ROLE LOGIN BOT -> nothing when LOGIN may submit for ROLE, else why not
#   checklist.sh canon    < BODY -> the body as text to compare
# The last four are what pr-quiz shares, so its submit follows the same rules.
#
# Items come from checklists/default.yml at this action's ref, changed by the
# repository's override file read from the BASE branch (see default.yml), so a
# pull request cannot drop an item by editing the override in its own diff.
#
# An item belongs to the script when its verify is automatic, otherwise to its
# `who`: author, reviewer or anyone. The automatic checks read facts, never run
# code, and are read again on every run, whoever ticked their boxes:
#   checks-green        REQUIRED_CHECK's latest run on the head concluded success
#   title-conventional  the title is a conventional commit header
#   issue-linked        the description closes an issue
#   commit-shape        exactly one commit, with a conventional subject
#   screenshots         the description's Screenshots section has an image or
#                       says "No UI change" (comments dropped, so the template's
#                       own hint does not count)
# null means the fact could not be read: the box keeps the state the App last
# wrote.
#
# An item with `when.exact-sync: false` is left out of a standards sync that is
# an exact copy of the templates, because its lines were reviewed in the
# template. exact_sync below says what counts as one, and any doubt keeps the
# item. The App posts that status just after it opens the pull request, so the
# first list may still hold the item; the run after PR Checks drops it.
#
# Every other role gets a section that ends in its submit box. A tick on an
# item counts for nothing until the section is submitted. Ticking submit hands
# in the section as it stands at that edit, and whoever ticked it vouches for
# all of it:
#   author    the pull request's author
#   reviewer  a member of the team the `review_team` repository property names,
#             who is not the author; with no team set, any person but the author.
#             While the token cannot read the team (MEMBERS=false), anyone but
#             the author with write access, and the comment says so
# Each section ends in `- [ ] Submit · <Role>`; pr-checklist.yml starts a run
# for a comment edit only while a `[x] Submit` or `[x] Reopen` box is in it.
#   anyone    any person
# Anyone else's submit is unticked, with a note. A submitted section is frozen:
# rendered as text, each item ✓ or ✗, with who submitted it and when, and a
# Reopen box, which gives the boxes back as they were. Anyone may reopen: it
# only withdraws a submission. A section that gains an item reopens itself, and
# so does one submitted at another tree of the head commit: a push changed the
# code it vouched for (a squash keeps the tree, so it reopens nothing). A submit
# counts only at the tree the list was last written at, so a push that lands
# before the submit's run cannot be vouched for by it.
#
# The comment must be the App's own (APP_SLUG): another bot, such as a pull
# request's own workflow, can post the same marker.
#
# Who did what comes from the comment's edit history, never from an event:
# each version there has its editor and its full body. The newest version the
# App wrote is the baseline. Submissions and the script's boxes are read from
# it and never from the comment as it is now, which anyone with write access
# can edit. Each later version is a person's edit, and the one that ticked a
# submit box says who submitted and what the section held. Only boxes the
# baseline rendered count, and anything else a person changed is rendered
# away. Each run grades the whole state, so a run GitHub dropped from the queue
# loses nothing: the next run reads the same history.
#
# When the history cannot be read, the run writes nothing and the result counts
# no submission. When it holds no version by the App within the 100 newest, or
# has lost the App's newest version, no later run could trust it either, so the
# run writes every section open again, with a note, as the new baseline. A
# write is skipped when the comment changed while the run graded it: the run
# for that edit is queued and writes instead. A submit whose edit GitHub cannot name an editor
# for, or that follows a deleted version, is unticked, asking for a new tick.
#
# The result, for the gate that reads it:
#   {"phase", "level", "items": N, "ticked": N, "open": [mandatory ids not
#    ticked], "complete": open is empty, "history": the history was read,
#    "roles": {"<role>": {"items": [ids], "submitted", "submitted_by",
#    "submitted_at"}}}
# A script's item is ticked when its fact holds; any other item only when its
# section is submitted with it ticked.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TASKS="$HERE/tasks.sh"
STATUSES_SH="$HERE/../merge-gate/statuses.sh"
LEVEL_SH="$HERE/../pr-level/level.sh"
FACTORY="$HERE/../factory/factory.sh"
DEFAULTS="${DEFAULTS:-$HERE/../../checklists/default.yml}"
VERIFIERS='checks-green title-conventional issue-linked commit-shape screenshots'
CONVENTIONAL='^(build|chore|ci|docs|feat|fix|perf|refactor|revert|style|test)(\([^)]+\))?!?: [^ ]'

out() { printf '%s=%s\n' "$1" "$2" >> "${GITHUB_OUTPUT:-/dev/null}"; printf '%s=%s\n' "$1" "$2"; }
tmpfile() { mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/checklist.$1.XXXXXX"; }

# The override from the base branch, as a file path, or nothing. Absent is
# normal; any other failure warns and uses the defaults alone.
fetch_override() {
  [ -n "${OVERRIDE:-}" ] && [ -n "${REPO:-}" ] || return 0
  local f err
  f=$(tmpfile override); err=$(tmpfile err)
  if gh api -H 'Accept: application/vnd.github.raw' "/repos/$REPO/contents/$OVERRIDE${BASE_REF:+?ref=$BASE_REF}" > "$f" 2> "$err"; then
    echo "$f"
  elif ! grep -q 'HTTP 404' "$err"; then
    echo "::warning title=pr-checklist::could not read $OVERRIDE from ${BASE_REF:-the default branch}, so the default checklist is used as it is" >&2
  fi
  rm -f "$err"
}

# exact_sync: env PR_PATH APP_SLUG REPO. `true` when the pull request is the
# App's own standards sync into the default branch and the App's newest
# `standards / exact` on the head is success, as merge-gate reads it; else
# `false`, also when the statuses cannot be read. A push has a new head with no
# status, so it is never exact. Other pull requests cost no API call.
exact_sync() {
  local sha statuses bot="${APP_SLUG:-}"
  [ -n "$bot" ] && [ -n "${PR_PATH:-}" ] || { echo false; return; }
  bot="${bot%"[bot]"}[bot]"
  sha=$(jq -r --arg bot "$bot" 'select(.head.ref == "chore/standards-sync" and .user.login == $bot
          and .base.ref != null and .base.ref == .base.repo.default_branch) | .head.sha // empty' "$PR_PATH")
  [ -n "$sha" ] || { echo false; return; }
  if ! statuses=$("$STATUSES_SH" read "$REPO" "$sha"); then
    echo "::warning title=pr-checklist::could not read the statuses on $sha, so the sync is not taken as an exact copy" >&2
    echo false; return
  fi
  if [ "$("$STATUSES_SH" app 'standards / exact' "$bot" <<<"$statuses")" = success ]; then echo true; else echo false; fi
}

# build: env LEVEL PHASE LABELS (JSON) TYPE FILES_PATH EXACT_SYNC (true or
# false, the default), OVERRIDE_PATH (a YAML file or empty). Every item comes out
# with all fields set, verify normalised, and its role: `auto` when a script
# ticks it, else its `who`. The ids submit-* and reopen-* are the sections' own
# boxes, so an item with one is dropped.
build() {
  local defaults override='{}' files='[]'
  defaults=$(yq -o=json '.' "$DEFAULTS")
  if [ -n "${OVERRIDE_PATH:-}" ] && [ -s "$OVERRIDE_PATH" ]; then
    override=$(yq -o=json '.' "$OVERRIDE_PATH" 2>/dev/null) \
      || { echo "::warning title=pr-checklist::the checklist override is not valid YAML, so the default checklist is used as it is" >&2; override='{}'; }
    [ -n "$override" ] && [ "$override" != null ] || override='{}'
  fi
  [ -z "${FILES_PATH:-}" ] || [ ! -s "$FILES_PATH" ] || files=$(jq -Rn '[inputs | select(length > 0)]' < "$FILES_PATH")
  # shellcheck disable=SC2016  # jq variables
  jq -c --argjson o "$override" --argjson files "$files" --argjson labels "${LABELS:-[]}" \
        --arg level "${LEVEL:?}" --arg phase "${PHASE:-pre}" --arg type "${TYPE:-}" --arg exact "${EXACT_SYNC:-false}" --arg verifiers "$VERIFIERS" '
    def list: if . == null then [] elif type == "array" then . else [.] end;
    ($verifiers | split(" ")) as $known
    | (.items // []) as $base
    | ($o.add // [] | list) as $add
    | ($o.remove // [] | list) as $remove
    | ($o.levels // {}) as $lv
    | ([$base[] | select(.id as $id | ($add | map(.id) | index($id)) == null)] + $add)
    | map(select(.id as $id | ($remove | index($id) | not) and ($id | tostring | test("^(submit|reopen)-") | not))
          | . + (if $lv[.id] then {levels: ($lv[.id] | list)} else {} end)
          | {id: (.id | tostring), text: ((.text // .id) | tostring | gsub("[\r\n]+"; " ") | gsub("<!--"; "")),
             phase: (.phase // "pre"), levels: (.levels | list), when: (.when // {}),
             who: (.who // "anyone"), verify: (.verify // "none"), mandatory: (.mandatory // false)}
          | .who = (if .who == "author" or .who == "reviewer" then .who else "anyone" end)
          | .verify = (if .who == "reviewer" then "none"
                       elif .verify == "none" or .verify == "agent" or (.verify as $v | $known | index($v)) then .verify
                       else "none" end)
          | .role = (if .verify == "none" or .verify == "agent" then .who else "auto" end)
          | select(.phase == $phase and (.levels | index($level)))
          | select(.when.paths as $re | ($re == null) or ($files | length == 0) or any($files[]; test($re)))
          | select(.when.label as $re | ($re == null) or any($labels[]; test($re)))
          | select((.when.type == null) or ((.when.type | list) | index($type)))
          | select((.when."exact-sync" == null) or ((.when."exact-sync" | tostring) == $exact)))' <<<"$defaults"
}

# verify: env ITEMS (build's JSON), PR_PATH, ISSUE, REPO, REQUIRED_CHECK.
verify() {
  local items pr ids id result='{}' v sha runs msg body
  items="${ITEMS:?}"; pr=$(cat "${PR_PATH:?}")
  ids=$(jq -r '.[] | select(.role == "auto") | .verify' <<<"$items" | sort -u)
  for id in $ids; do
    v=null
    case "$id" in
      checks-green)
        sha=$(jq -r '.head.sha // empty' <<<"$pr")
        # A head that was just opened or pushed has no finished run yet.
        case "$(jq -r '.action // ""' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null)" in
          opened|synchronize) v=false; sha='' ;;
        esac
        if [ -n "$sha" ] && [ -n "${REQUIRED_CHECK:-}" ] \
           && runs=$(gh api -X GET "/repos/$REPO/commits/$sha/check-runs" -f check_name="$REQUIRED_CHECK" -f filter=latest \
                       --jq '[.check_runs[] | .conclusion]' 2>/dev/null); then
          v=$(jq 'length > 0 and all(.[]; . == "success")' <<<"$runs")
        fi ;;
      title-conventional)
        v=$(jq --arg re "$CONVENTIONAL" '(.title // "") | test($re)' <<<"$pr") ;;
      issue-linked)
        if [ -n "${ISSUE:-}" ] || [ -n "$(jq -r '.body // ""' <<<"$pr" | "$FACTORY" closes)" ]; then v=true; else v=false; fi ;;
      commit-shape)
        if [ "$(jq -r '.commits // 0' <<<"$pr")" != 1 ]; then v=false
        elif msg=$(gh api "/repos/$REPO/pulls/$(jq -r .number <<<"$pr")/commits" --jq '.[0].commit.message' 2>/dev/null); then
          v=$(jq -n --arg m "$(printf '%s\n' "$msg" | sed -n 1p)" --arg re "$CONVENTIONAL" '$m | test($re)')
        fi ;;
      screenshots)
        body=$(jq -r '.body // ""' <<<"$pr" | tr -d '\r' | "$LEVEL_SH" uncomment | awk '
          /^#/ { insec = (tolower($0) ~ /screenshot/); next }
          insec')
        if printf '%s\n' "$body" | grep -qiE '!\[|<img|user-attachments/|https?://[^ )]+\.(png|jpe?g|gif|webp|mp4|mov)|no ui change'; then
          v=true; else v=false; fi ;;
    esac
    result=$(jq -c --arg k "$id" --argjson v "$v" '. + {($k): $v}' <<<"$result")
  done
  # Keyed by item id: every item with that verify gets its answer.
  jq -c --argjson r "$result" '[.[] | select(.role == "auto") | {key: .id, value: $r[.verify]}] | from_entries' <<<"$items"
}


# history: env APP_SLUG, and COMMENT_NODE_ID or COMMENT_ID and REPO. The
# comment cut at its baseline, the newest version by its author, which must be
# the App APP_SLUG names: any other bot's comment can carry the same marker.
#   {"why": "" or why it cannot be graded, "current": body now, "tree": the
#    head commit's tree, "base": the
#    baseline's body, "later": [{at, by, bot, body}] the edits after it}
# A comment never edited is its own baseline. A version deleted from the history
# has a null body. Fails when the history cannot be read.
history() {
  local node="${COMMENT_NODE_ID:-}"
  [ -n "$node" ] || node=$(gh api "/repos/$REPO/issues/comments/${COMMENT_ID:?}" --jq .node_id)
  # shellcheck disable=SC2016  # GraphQL and jq variables
  gh api graphql -f id="$node" -f query='query($id: ID!) { node(id: $id) { ... on IssueComment {
      author { __typename login } body
      pullRequest { commits(last: 1) { nodes { commit { tree { oid } } } } }
      userContentEdits(first: 100) { nodes { createdAt editedAt deletedAt editor { __typename login } diff } } } } }' \
  | jq -ce --arg slug "$(tr '[:upper:]' '[:lower:]' <<<"$APP_SLUG")" '.data.node | select(. != null)
      | def login: (. // "") | ascii_downcase | sub("\\[bot\\]$"; "");
        (.author.__typename == "Bot" and (.author.login | login) == $slug) as $bot | ((.body // "") | gsub("\r"; "")) as $now
      | [.userContentEdits.nodes | reverse[]
         | {at: (.editedAt // .createdAt), by: (.editor.login | login), bot: (.editor.__typename == "Bot"),
            body: (if .deletedAt == null and .diff != null then .diff | gsub("\r"; "") else null end)}] as $v
      | (if $v == [] then [{by: $slug, bot: $bot, body: $now}] else $v end) as $v
      | ([range(0; $v | length) | select($v[.].bot and $v[.].by == $slug)] | last) as $b
      | {current: $now, tree: (.pullRequest.commits.nodes[0].commit.tree.oid // ""),
         why: (if ($bot | not) then "the comment was not written by the App (\($slug))"
               elif $b == null then "no version by the App is among the 100 newest"
               elif $v[$b].body == null then "the App'"'"'s newest version was deleted from the history"
               else "" end),
         base: (if $b == null then "" else $v[$b].body // "" end),
         later: (if $b == null then [] else $v[$b + 1:] end)}'
}

# team: the review team's slug from the `review_team` property, read from
# PROPERTIES (the payload's repository.custom_properties) or, when that is not
# an object, the repository. Empty when unset; `?` when it could not be read or
# is not a slug, which no one is a member of.
team() {
  local props="${PROPERTIES:-}" v
  if ! jq -e 'type == "object"' > /dev/null 2>&1 <<<"$props"; then
    props=$(gh api "/repos/$REPO" --jq '.custom_properties // {}' 2>/dev/null) || props='?'
  fi
  v=$(jq -r '.review_team // "" | if type == "array" then .[0] // "" else tostring end' <<<"$props" 2>/dev/null) || v='?'
  v="${v#@}"; v="${v#"${REPO%%/*}"/}"
  if [ -n "$v" ] && [[ ! "$v" =~ ^[a-z0-9][a-z0-9._-]*$ ]]; then
    echo "::warning title=pr-checklist::the review_team property $([ "$v" = '?' ] && echo 'could not be read' || echo "is '$v', which is not a team slug"), so no one submits for the reviewer" >&2
    v='?'
  fi
  printf '%s' "$v"
}

# may ROLE LOGIN BOT: nothing when LOGIN may submit for ROLE, `~write` when
# only write access let them (REVIEWERS=writers), else why not.
# env AUTHOR, TEAM, REPO, REVIEWERS.
may() {
  local role="$1" who="$2" bot="$3" st err same=false
  [ "$bot" != true ] || { echo "a bot does not submit"; return; }
  [ "$(tr '[:upper:]' '[:lower:]' <<<"$who")" != "$(tr '[:upper:]' '[:lower:]' <<<"${AUTHOR:-}")" ] || same=true
  case "$role" in
    author)
      [ "$same" = true ] || echo "only the author of the pull request submits it" ;;
    reviewer)
      if [ "$same" = true ]; then echo "the author does not submit the reviewer's section"; return; fi
      case "${REVIEWERS:-anyone}" in
        nobody) echo "the review team could not be read" ;;
        writers)
          if ! st=$(gh api "/repos/$REPO/collaborators/$who/permission" --jq .permission 2> /dev/null); then
            echo "the permission of @$who could not be read"
          elif grep -qxE 'admin|maintain|write' <<<"$st"; then echo "~write"
          else echo "only someone with write access submits it while the App cannot read the review team"
          fi ;;
        team)
          err=$(tmpfile member)
          if st=$(gh api "/orgs/${REPO%%/*}/teams/$TEAM/memberships/$who" --jq .state 2> "$err"); then
            [ "$st" = active ] || echo "only a member of @${REPO%%/*}/$TEAM submits it"
          elif grep -q 'HTTP 404' "$err"; then echo "only a member of @${REPO%%/*}/$TEAM submits it"
          else echo "the review team's members could not be read (the App needs the organization's Members: read)"
          fi
          rm -f "$err" ;;
      esac ;;
  esac
}

# The comment as text to compare: no sticky marker, no CR, no trailing space,
# no blank lines at either end.
canon() {
  tr -d '\r' | sed -e '/^<!-- dodi-sticky: .* -->$/d' -e 's/[[:space:]]*$//' \
    | awk 'NF { for (; blank > 0; blank--) print ""; print; seen = 1; next } seen { blank++ }'
}

# grade ITEMS CUT: each role's section as it is now,
#   [{role, act, states, by, bot, at, snap, rec, new}]
# act: open, frozen (rec), submit (by, bot, at, snap), unconfirmed, stale (the
# head moved since the App last wrote the list), reopen (by), grown (new) or moved (the head's tree is no longer TREE's, the one it was
# submitted at; a squash keeps the tree). CUT is {base, current, later: [{by, bot, at, deleted,
# boxes}], state}, the boxes parsed.
grade() {
  # shellcheck disable=SC2016
  jq -c --argjson items "$1" --arg tree "${TREE:-}" '
    .base as $bb | .current as $cb | .later as $L | .state as $st
    | ($L | any(.deleted)) as $gap
    | def ticked($b; $x): ($b[$x].checked // false);
      # The last edit that ticked box X: checked in it, not in the version before.
      def flip($x): [range(0; $L | length) as $i
                     | select(ticked($L[$i].boxes; $x) and (ticked(if $i == 0 then $bb else $L[$i - 1].boxes end; $x) | not))
                     | $i] | last;
      # Only a box the baseline rendered counts.
      def box($b; $id): if $bb[$id] then ticked($b; $id) else false end;
    ["author", "reviewer", "anyone"] | map(. as $r | [$items[] | select(.role == $r) | .id] | select(length > 0) as $ids
      | ($st.submitted[$r] // null) as $rec
      | {role: $r}
      + if $rec != null then
          if $bb["reopen-" + $r] and ticked($cb; "reopen-" + $r) then
            flip("reopen-" + $r) as $i | {act: "reopen", by: (if $i == null then "" else $L[$i].by end), states: $rec.items}
          elif ($ids - ($rec.items | keys)) != [] then {act: "grown", new: ($ids - ($rec.items | keys)), states: $rec.items}
          elif $tree != "" and ($rec.tree // "") != $tree then {act: "moved", states: $rec.items}
          else {act: "frozen", rec: $rec} end
        else
          ([$ids[] | {key: ., value: box($cb; .)}] | from_entries) as $open
          | if $bb["submit-" + $r] and ticked($cb; "submit-" + $r) then
              flip("submit-" + $r) as $i
              | if $gap or $i == null or $L[$i].by == "" then {act: "unconfirmed", states: $open}
                # The list was last written at another tree: the code moved
                # under the tick, so whoever ticked may not have seen it.
                elif ($st.tree // "") != $tree then {act: "stale", states: $open}
                else {act: "submit", by: $L[$i].by, bot: $L[$i].bot, at: $L[$i].at, states: $open,
                      snap: ([$ids[] | {key: ., value: box($L[$i].boxes; .)}] | from_entries)} end
            else {act: "open", states: $open} end
        end)' <<<"$2"
}

# render ITEMS STATES FROZEN NOTES: the comment body on stdout, NOTES a JSON
# array of lines. env LEVEL PHASE REASONS MENTION AUTHOR TEAM REPO.
render() {
  local heading intro team_line
  if [ "${PHASE:-pre}" = post ]; then
    heading="### After merge · ${LEVEL}"
    intro="${MENTION:+@$MENTION merged this. }These are its follow-ups. Tick each one as it is done, then submit the section."
  else
    heading="### Before merge · ${LEVEL}"
    intro="A tick counts once its section is submitted: whoever ticks the section's submit box vouches for the whole section as it stands. The script's boxes follow the facts it reads, whoever ticks them."
  fi
  case "${REVIEWERS:-anyone}" in
    anyone)  team_line='anyone but the author submits' ;;
    nobody)  team_line='the review team could not be read, so no one submits yet' ;;
    writers) team_line="anyone with write access but the author submits, because the App cannot read @${REPO%%/*}/$TEAM's members yet" ;;
    *)       team_line="a member of @${REPO%%/*}/$TEAM who is not the author submits" ;;
  esac
  printf '%s\n\n' "$heading"
  [ -z "${REASONS:-}" ] || printf 'Level %s: %s.\n\n' "$LEVEL" "$REASONS"
  printf '%s\n\n' "$intro"
  [ "$(jq length <<<"$1")" != 0 ] || printf '_Nothing to tick at this level._\n\n'
  # shellcheck disable=SC2016
  jq -r --argjson st "$2" --argjson fz "$3" --argjson notes "$4" --arg author "${AUTHOR:-}" --arg team "$team_line" --arg tree "${TREE:-}" '
    def title: {author: "Author", reviewer: "Reviewer", anyone: "Anyone"}[.];
    def line: ([if .verify == "agent" then "_agent may tick_" else empty end, if .mandatory then empty else "optional" end] | join(", ")) as $t
              | .text + (if $t == "" then "" else " · " + $t end);
    def box: "- [\(if $st[.id] then "x" else " " end)] \(line) <!-- item:\(.id) -->";
    ({author: (if $author == "" then "the author submits" else "@\($author) submits" end), reviewer: $team, anyone: "anyone submits"}) as $who
    | . as $it
    | ([$it[] | select(.role == "auto")] | if length == 0 then [] else ["**Checked by a script**"] + map(box) + [""] end)
      + ([("author", "reviewer", "anyone") as $r | [$it[] | select(.role == $r)] | select(length > 0)
          | if $fz[$r] then
              ["**\($r | title)** · submitted by @\($fz[$r].by) on \($fz[$r].at | sub("T"; " ") | .[0:16]) UTC"]
              + map("- \(if $fz[$r].items[.id] then "✓" else "✗" end) \(line)")
              + ["- [ ] Reopen <!-- item:reopen-\($r) -->", ""]
            else
              ["**\($r | title)** · \($who[$r])"] + map(box) + ["- [ ] Submit · \($r | title) <!-- item:submit-\($r) -->", ""]
            end] | add // [])
      + (if $notes == [] then [] else $notes + [""] end)
      + ["<!-- checklist-state: \({submitted: $fz, tree: $tree} | tojson) -->"]
    | .[]' <<<"$1"
}

# result ITEMS STATES FROZEN HISTORY_OK: what the gate reads.
result() {
  # shellcheck disable=SC2016
  jq -cn --argjson items "$1" --argjson st "$2" --argjson fz "$3" --argjson ok "$4" \
         --arg level "${LEVEL:-}" --arg phase "${PHASE:-pre}" '
    [$items[] | {id, mandatory, role,
       checked: (if .role == "auto" then ($st[.id] // false) else ($fz[.role].items[.id] // false) end)}] as $all
    | {phase: $phase, level: $level, items: ($all | length), ticked: ([$all[] | select(.checked)] | length),
       open: [$all[] | select(.mandatory and (.checked | not)) | .id], history: $ok,
       roles: ([$all[] | select(.role != "auto") | .role] | unique
               | map({key: ., value: (. as $r | {items: [$all[] | select(.role == $r) | .id], submitted: ($fz[$r] != null),
                                     submitted_by: ($fz[$r].by // ""), submitted_at: ($fz[$r].at // "")})}) | from_entries)}
    | .complete = (.open | length == 0)'
}

# run: build the items, grade the comment (COMMENT_ID or COMMENT_NODE_ID; none
# when there is no comment yet), read the facts, render. env as build and
# verify, plus REASONS MENTION AUTHOR OVERRIDE PROPERTIES; the override is read
# from the pull request's base. Writes items, body-path, changed, result.
run() {
  local items hist ok=true why='' current='' cut='{"base": {}, "current": {}, "later": [], "state": {}}' graded='[]'
  local verified='{}' allowed='{}' restart=false role by bot g body_path live TREE=''
  [ -z "${PR_PATH:-}" ] || BASE_REF=$(jq -r '.base.ref // ""' "$PR_PATH")
  # An edit of the post-merge comment has no merged_by in its payload.
  if [ "${PHASE:-pre}" = post ] && [ -z "${MENTION:-}" ] && [ -n "${PR_PATH:-}" ]; then
    MENTION=$(jq -r '.merged_by.login // ""' "$PR_PATH")
  fi
  [ -n "${OVERRIDE_PATH:-}" ] || OVERRIDE_PATH=$(fetch_override)
  export OVERRIDE_PATH
  items=$(EXACT_SYNC=$(exact_sync) build)
  TEAM=$(team); export TEAM
  # Who submits the reviewer's section: team, writers (the token cannot read
  # the team), anyone (no team set) or nobody (the team could not be read).
  case "$TEAM" in
    '')  REVIEWERS=anyone ;;
    '?') REVIEWERS=nobody ;;
    *)   REVIEWERS=team; [ "${MEMBERS:-}" != false ] || REVIEWERS=writers ;;
  esac
  if [ -n "${COMMENT_ID:-}${COMMENT_NODE_ID:-}" ]; then
    if [ -z "${APP_SLUG:-}" ]; then why="no App slug was given, so the comment's author cannot be checked"
    elif ! hist=$(history 2> /dev/null); then why="the comment's edit history could not be read"
    else why=$(jq -r .why <<<"$hist"); current=$(jq -r .current <<<"$hist"); fi
    if [ -n "$why" ]; then
      ok=false
      case "$why" in
        # The history no longer reaches the App's last version, so nothing in
        # it can be trusted, and no later run could either: start every section
        # again from a fresh baseline.
        "no version by the App"*|"the App's newest version was deleted"*)
          restart=true
          echo "::warning title=pr-checklist::$why, so every section starts open again and no submission counts" >&2 ;;
        *) echo "::warning title=pr-checklist::$why, so nothing was written and no submission counts" >&2 ;;
      esac
    else
      # Every version's boxes in one pass: baseline, now, then each edit.
      # shellcheck disable=SC2016
      cut=$(jq -c --argjson p "$(jq -c '[.base, .current] + [.later[].body]' <<<"$hist" | "$TASKS" parse-many)" '
        {base: $p[0], current: $p[1], later: [.later | to_entries[] | .value + {deleted: (.value.body == null), boxes: $p[.key + 2]} | del(.body)],
         state: ([.base | split("\n")[] | select(test("^\\s*<!-- checklist-state: .* -->\\s*$"))
                  | sub("^\\s*<!-- checklist-state: "; "") | sub(" -->\\s*$"; "") | (try fromjson catch null)
                  | select(type == "object")][0] // {})}' <<<"$hist")
      # The head's tree a submission is tied to; after the merge it is final.
      [ "${PHASE:-pre}" = post ] || TREE=$(jq -r .tree <<<"$hist")
      graded=$(grade "$items" "$cut")
    fi
  fi
  # A list written without the history (a new one, or one started again) still
  # records the tree it was written at, so the next submit can be held to it.
  if [ -z "$TREE" ] && [ "${PHASE:-pre}" != post ] && [ -n "${PR_PATH:-}" ]; then
    TREE=$(gh api "/repos/$REPO/git/commits/$(jq -r .head.sha "$PR_PATH")" --jq .tree.sha 2> /dev/null) || TREE=''
  fi

  # Who may submit: the API is read only for a submit to judge.
  while IFS=$'\t' read -r role by bot; do
    [ -n "$role" ] || continue
    allowed=$(jq -c --arg r "$role" --arg w "$(may "$role" "$by" "$bot")" '. + {($r): $w}' <<<"$allowed")
  done < <(jq -r '.[] | select(.act == "submit") | [.role, .by, .bot] | @tsv' <<<"$graded")
  [ -z "${PR_PATH:-}" ] || verified=$(ITEMS="$items" verify)

  # The sections' states, the frozen ones and the notes. A script's box whose
  # fact is unknown (null) keeps the state the App last wrote.
  # shellcheck disable=SC2016
  g=$(jq -c --argjson g "$graded" --argjson ok "$allowed" --argjson v "$verified" --argjson bb "$(jq -c .base <<<"$cut")" \
            --argjson restart "$restart" --arg tree "${TREE:-}" '
    ([$g[] | .states // {}] | add // {}) as $open
    | def allowed($r): $ok[$r] == "" or ($ok[$r] | startswith("~"));
      {states: (map({key: .id, value: (if .role != "auto" then ($open[.id] // false)
                                        elif ($v[.id] | type) == "boolean" then $v[.id] else ($bb[.id].checked // false) end)}) | from_entries),
       frozen: ([$g[] | select(.act == "frozen") | {key: .role, value: .rec}]
                + [$g[] | select(.act == "submit" and allowed(.role)) | {key: .role, value: {by, at, items: .snap, tree: $tree}}] | from_entries),
       notes: ((if $restart then ["> Started again: the edit history no longer reaches this list'"'"'s last version, so no submission could be read. Submit each section again."] else [] end)
               + [$g[] | if .act == "submit" and $ok[.role] == "~write" then "> Accepted: @\(.by)'"'"'s submit for the \(.role) section on write access, because the App cannot read the review team'"'"'s members yet."
                      elif .act == "submit" and (allowed(.role) | not) then "> Undone: @\(.by)'"'"'s submit for the \(.role) section: \($ok[.role])."
                      elif .act == "stale" then "> Undone: the submit for the \(.role) section, because the code changed after this list was last written. Look at the change, then tick it again."
                      elif .act == "unconfirmed" then "> Undone: the submit for the \(.role) section, because the edit history does not say who ticked it. Tick it again."
                      elif .act == "reopen" then "> Reopened: the \(.role) section\(if .by != "" then ", by @" + .by else "" end)."
                      elif .act == "moved" then "> Reopened: the \(.role) section, because the code changed since it was submitted."
                      elif .act == "grown" then "> Reopened: the \(.role) section, because it gained \(.new | join(", ")) since it was submitted."
                      else empty end])}' <<<"$items")

  body_path=$(tmpfile body)
  render "$items" "$(jq -c .states <<<"$g")" "$(jq -c .frozen <<<"$g")" "$(jq -c .notes <<<"$g")" > "$body_path"
  out items "$items"
  out body-path "$body_path"
  # Nothing is written without the history, except to start again; a tick on
  # an item renders the same comment, so it writes nothing either.
  if { [ "$ok" = true ] || [ "$restart" = true ]; } && [ "$(canon < "$body_path")" != "$(printf '%s\n' "$current" | canon)" ]; then
    # An edit made since the history was read would fall behind this write,
    # the new baseline, and be lost. Its own run is queued: leave it to that.
    if [ -n "${COMMENT_ID:-}" ] && live=$(gh api "/repos/$REPO/issues/comments/$COMMENT_ID" --jq .body 2> /dev/null) \
       && [ "$(printf '%s\n' "$live" | canon)" != "$(printf '%s\n' "$current" | canon)" ]; then
      echo "the comment was edited while this run graded it; the run for that edit writes it" >&2
      out changed false
    else out changed true; fi
  else out changed false; fi
  out result "$(result "$items" "$(jq -c .states <<<"$g")" "$(jq -c .frozen <<<"$g")" "$ok")"
}

case "${1:-}" in
  build)  build ;;
  verify) verify ;;
  run)    run ;;
  history) history ;;
  team)   team ;;
  may)    shift; may "$@" ;;
  canon)  canon ;;
  *) echo "usage: checklist.sh build|verify|run|history|team|may|canon" >&2; exit 2 ;;
esac
