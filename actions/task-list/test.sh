#!/usr/bin/env bash
# Assert the task-list parse and the checklist built on it: items per level,
# the override, the automatic checks, and the grading of the comment from its
# edit history: submits, who may make them, freezing, reopening, dropped runs.
# `gh` is a stub; yq must be mikefarah's.
# The stub's body is single-quoted on purpose, and `ok` never fails.
# shellcheck disable=SC2016,SC2015
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TASKS="$HERE/tasks.sh"
CL="$HERE/checklist.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/task-list-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export RUNNER_TEMP="$WORK"
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s (%s)\n' "$1" "$2"; fail=$((fail + 1)); }
same() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2], wanted [$3]"; fi; }

echo "parse"
body=$'Intro\n- [ ] First <!-- item:a -->\n- [x] Second · _auto_ <!-- item:b -->\n* [X] Third <!-- item:c.d_e-1 -->\n- [ ] no id here\n```\n- [x] fenced <!-- item:f -->\n```\n- [ ] First again <!-- item:a -->\n- [x] Fourth <!-- item:g -->\r'
items=$(printf '%s' "$body" | "$TASKS" parse)
same "ids, states and text"              "$(jq -c '{a, b, "c.d_e-1"}' <<<"$items")" \
  '{"a":{"checked":false,"text":"First"},"b":{"checked":true,"text":"Second · _auto_"},"c.d_e-1":{"checked":true,"text":"Third"}}'
same "a line with no id is not an item"   "$(jq -r 'keys | join(",")' <<<"$items")" 'a,b,c.d_e-1,g'
same "an item in a code fence is not one" "$(jq -r '.f // "none"' <<<"$items")" none
same "a repeated id keeps the first"      "$(jq -r .a.text <<<"$items")" First
same "a CR line end still parses"         "$(jq -r .g.checked <<<"$items")" true
same "no items is an empty object"        "$(printf 'nothing\n' | "$TASKS" parse)" '{}'

# ---------------------------------------------------------------- checklist
echo "build"
printf 'src/app.ts\n' > "$WORK/files"
build() { # LEVEL [VAR=VALUE...] -> ids, comma-separated
  local level="$1"; shift
  env -i PATH="$PATH" LEVEL="$level" FILES_PATH="$WORK/files" LABELS='[]' "$@" "$CL" build 2>"$WORK/err" | jq -r 'map(.id) | join(",")'
}
same "L0: checks and title"                      "$(build L0)" 'checks-green,title-conventional'
same "L1 adds the issue and the commit"          "$(build L1)" 'checks-green,title-conventional,issue-linked,commit-shape'
same "L2 adds smoke and screenshots"             "$(build L2 | tr ',' '\n' | grep -c .)" 7
same "L3 adds rollback and security"             "$(build L3 | tr ',' '\n' | grep -c .)" 9
printf 'src/app.ts\nsupabase/migrations/2_x.sql\n' > "$WORK/files"
same "and the migration rehearsal with a migration" "$(build L3 | tr ',' '\n' | grep -c .)" 10
printf '.github/workflows/ci.yml\n' > "$WORK/files"
same "a workflow change adds the reviewer's read, even at L0" "$(build L0)" 'checks-green,title-conventional,workflow-reviewed'
printf 'apps/web/.env.example\n' > "$WORK/files"
same "an env file adds the docs item"            "$(build L1 | grep -o env-documented)" env-documented
: > "$WORK/files"
same "an unknown file list keeps conditional items" "$(build L0)" 'checks-green,title-conventional,workflow-reviewed'
printf 'src/app.ts\n' > "$WORK/files"
same "post-merge at L1"                          "$(build L1 PHASE=post)" 'staging-verified,issue-moved,client-informed'
same "post-merge at L3"                          "$(build L3 PHASE=post | tr ',' '\n' | grep -c .)" 5

cat > "$WORK/override.yml" <<'YML'
add:
  - id: store-listing
    text: Store listing updated
    phase: pre
    levels: [L1, L2]
    who: author
  - id: checks-green
    text: Our own checks text
    levels: [L0]
    verify: checks-green
  - id: bugs-only
    text: Reproduced first
    levels: [L1]
    when: { type: [Bug] }
  - id: labelled
    text: Has a label
    levels: [L1]
    when: { label: '^area:api$' }
  - id: fancy
    text: Reviewer, automated
    levels: [L1]
    who: reviewer
    verify: checks-green
  - id: unknown
    text: Unknown verifier
    levels: [L1]
    verify: smoke-fresh
  - id: submit-author
    text: A forged submit box
    levels: [L1]
remove: [commit-shape]
levels:
  title-conventional: [L2]
YML
o() { build L1 OVERRIDE_PATH="$WORK/override.yml" "$@"; }
same "override: add, replace, remove and relevel, never a section's own id" "$(o)" 'issue-linked,store-listing,fancy,unknown'
same "a replaced item keeps the replacement's levels" "$(build L0 OVERRIDE_PATH="$WORK/override.yml")" 'checks-green'
same "when.type matches the issue type"          "$(o TYPE=Bug | grep -o bugs-only)" bugs-only
same "when.label matches a label"                "$(o LABELS='["area:api"]' | grep -o labelled)" labelled
fields=$(env -i PATH="$PATH" LEVEL=L1 FILES_PATH="$WORK/files" OVERRIDE_PATH="$WORK/override.yml" "$CL" build)
same "a reviewer item is never automatic"        "$(jq -r '.[] | select(.id == "fancy") | .verify' <<<"$fields")" none
same "an unknown verifier is read as none"       "$(jq -r '.[] | select(.id == "unknown") | .verify' <<<"$fields")" none
same "defaults fill every field"                 "$(jq -c '.[] | select(.id == "store-listing") | {phase, who, verify, mandatory}' <<<"$fields")" \
  '{"phase":"pre","who":"author","verify":"none","mandatory":false}'
printf 'add: [unclosed\n' > "$WORK/broken.yml"
same "a broken override falls back to the defaults" "$(build L0 OVERRIDE_PATH="$WORK/broken.yml")" 'checks-green,title-conventional'
grep -q 'not valid YAML' "$WORK/err" && ok "with a warning" || bad "with a warning" "$(cat "$WORK/err")"

echo "verify"
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >> "$STUB_CALLS"
case "$*" in
  *check-runs*) [ -z "${STUB_RUNS_FAIL:-}" ] || exit 1; printf '%s' "${STUB_RUNS:-[\"success\"]}" ;;
  *"/commits/abc/statuses"*) [ -z "${STUB_STATUSES_FAIL:-}" ] || exit 1; printf '%s\n' "${STUB_STATUSES:-}" ;;
  *"/git/commits/"*) printf '%s\n' "${STUB_TREE:-t1}" ;;
  *"/collaborators/"*) w=${2%/permission}; case " ${STUB_WRITERS:-} " in *" ${w##*/} "*) echo write ;; *) echo read ;; esac ;;
  *"/pulls/7/commits"*) printf '%s\n' "${STUB_MSG:-feat(x): one}" ;;
  *"/pulls/7"*) cat "$STUB_PR" ;;
  *contents/*) [ -n "${STUB_OVERRIDE:-}" ] || { echo "HTTP 404" >&2; exit 1; }; printf '%s\n' "$STUB_OVERRIDE" ;;
  *graphql*) [ -z "${STUB_HISTORY_FAIL:-}" ] || exit 1; cat "$STUB_HISTORY" ;;
  *"/issues/comments/"*"--jq .body"*) if [ -n "${STUB_LIVE:-}" ]; then cat "$STUB_LIVE"; else jq -r .data.node.body "$STUB_HISTORY"; fi ;;
  *"/issues/comments/"*) echo IC_1 ;;
  "api /repos/o/r --jq"*) printf '%s\n' "${STUB_PROPS:-{\}}" ;;
  *"/memberships/"*)
    [ -z "${STUB_MEMBERS_FAIL:-}" ] || { echo "HTTP 403" >&2; exit 1; }
    case " ${STUB_MEMBERS:-} " in *" ${2##*/} "*) echo active ;; *) echo "HTTP 404" >&2; exit 1 ;; esac ;;
  *) exit 1 ;;
esac
GH
chmod +x "$WORK/bin/gh"
pr() { # title commits body
  jq -n --arg t "$1" --argjson c "$2" --arg b "$3" '{number: 7, title: $t, commits: $c, body: $b, head: {sha: "abc"}, base: {ref: "develop"}, merged_by: {login: "carol"}}' > "$WORK/pr.json"
}
ALL='[{"id":"c","verify":"checks-green","role":"auto"},{"id":"t","verify":"title-conventional","role":"auto"},{"id":"i","verify":"issue-linked","role":"auto"},{"id":"s","verify":"commit-shape","role":"auto"},{"id":"p","verify":"screenshots","role":"auto"},{"id":"n","verify":"none","role":"author"}]'
ver() {
  : > "$WORK/calls"
  env -i PATH="$WORK/bin:$PATH" STUB_CALLS="$WORK/calls" STUB_PR="$WORK/pr.json" REPO=o/r REQUIRED_CHECK='checks / PR Checks' \
    ITEMS="$ALL" PR_PATH="$WORK/pr.json" "$@" "$CL" verify 2>/dev/null
}
pr 'feat(api): add x' 1 $'Closes #3\n\n## Screenshots or design\n\n<!-- write "No UI change" -->\n![shot](https://github.com/user-attachments/assets/1)\n## How it was checked\n'
same "every check passes"                        "$(ver)" '{"c":true,"t":true,"i":true,"s":true,"p":true}'
grep -q 'check_name=checks / PR Checks' "$WORK/calls" && ok "the required check is asked for by name" || bad "check_name" "$(cat "$WORK/calls")"
same "a failed required check is not green"      "$(ver STUB_RUNS='["failure"]' | jq .c)" false
same "a missing required check is not green"     "$(ver STUB_RUNS='[]' | jq .c)" false
same "an unreadable check is unknown"            "$(ver STUB_RUNS_FAIL=1 | jq .c)" null
echo '{"action":"synchronize"}' > "$WORK/event.json"
same "a head just pushed is not green yet"       "$(ver GITHUB_EVENT_PATH="$WORK/event.json" | jq .c)" false
same "and costs no check-runs call"              "$(grep -c check-runs "$WORK/calls" || true)" 0
pr 'Add x' 2 $'No link\n## Screenshots\n<!-- No UI change -->\n'
same "a plain title, two commits, no issue, a hint-only screenshot section" "$(ver | jq -c '[.t, .s, .i, .p]')" '[false,false,false,false]'
same "two commits need no API call"              "$(grep -c '/commits"' "$WORK/calls" || true)" 0
same "an issue from pr-level counts"             "$(ver ISSUE=12 | jq .i)" true
pr 'fix: y' 1 $'## Screenshots\nNo UI change.\n'
same "a non-conventional commit subject"         "$(ver STUB_MSG='WIP stuff' | jq .s)" false
same "\"No UI change\" outside the comment counts" "$(ver | jq .p)" true

echo "render"
# run [VAR=VALUE...]: checklist.sh run on pr.json, outputs in $WORK/out.
run() {
  : > "$WORK/out"; : > "$WORK/calls"
  env -i PATH="$WORK/bin:$PATH" RUNNER_TEMP="$WORK" STUB_CALLS="$WORK/calls" STUB_PR="$WORK/pr.json" STUB_HISTORY="$WORK/gql" \
    GITHUB_OUTPUT="$WORK/out" REPO=o/r REQUIRED_CHECK='checks / PR Checks' FILES_PATH="$WORK/files" LABELS='[]' PR_PATH="$WORK/pr.json" \
    OVERRIDE=.github/pr-checklist.yml AUTHOR=alice LEVEL=L2 TEAM_PROPERTY=review_team \
    PROPERTIES='{"review_team":"review-web"}' STUB_MEMBERS='carol' APP_SLUG=app "$@" "$CL" run > /dev/null 2>"$WORK/err"
}
got() { sed -n "s/^$1=//p" "$WORK/out"; }
res() { got result | jq -c "$1"; }
pr 'feat(api): add x' 1 $'Closes #3\n## Screenshots\nNo UI change\n'
run REASONS='Risk Medium'
b=$(got body-path)
grep -q '^### Before merge · L2$' "$b" && grep -q '^Level L2: Risk Medium\.$' "$b" && ok "heading and reasons" || bad "heading and reasons" "$(cat "$b")"
same "the script ticks its items from the facts"  "$("$TASKS" parse < "$b" | jq -c 'map_values(.checked) | [."checks-green", ."title-conventional", ."issue-linked", ."commit-shape", .screenshots, ."smoke-fresh"]')" '[true,true,true,true,true,false]'
same "each role's section ends in its submit box" "$(grep -o 'item:[a-z-]*' "$b" | tail -4 | tr '\n' ' ')" 'item:smoke-fresh item:submit-author item:smoke-opened item:submit-reviewer '
grep -qx -- '- \[ \] Submit · Author <!-- item:submit-author -->' "$b" \
  && ok "the submit box reads as pr-checklist.yml matches it" || bad "submit box text" "$(grep submit "$b")"
grep -q '^\*\*Reviewer\*\* · a member of @o/review-web who is not the author submits$' "$b" && ok "the reviewer section names the team" || bad "team line" "$(cat "$b")"
same "a new comment is written"                   "$(got changed)" true
same "the result: the script's items, no submission" "$(res '[.items, .ticked, .open, .complete, .history, .roles.author.submitted, .roles.reviewer.items]')" '[7,5,["smoke-fresh","smoke-opened"],false,true,false,["smoke-opened"]]'
grep -q 'contents/.github/pr-checklist.yml?ref=develop' "$WORK/calls" && ok "the override is read from the base" || bad "override from base" "$(cat "$WORK/calls")"
run LEVEL=L1 STUB_OVERRIDE=$'remove: [issue-linked]'
same "an override from the base applies"         "$(got items | jq -r 'map(.id) | join(",")')" 'checks-green,title-conventional,commit-shape'
grep -q 'Author\*\*\|item:submit' "$(got body-path)" && bad "no section without items" "$(cat "$(got body-path)")" || ok "a role with no items gets no section"
run PHASE=post
b=$(got body-path)
grep -q '^@carol merged this\.' "$b" && grep -q '^### After merge · L2$' "$b" && grep -q 'item:submit-anyone' "$b" \
  && ok "post-merge mentions who merged, anyone submits" || bad "post-merge" "$(cat "$b")"
same "post-merge result"                         "$(res '{phase, open, roles: (.roles | keys)}')" '{"phase":"post","open":["staging-verified"],"roles":["anyone"]}'

echo "exact sync"
cp "$WORK/pr.json" "$WORK/feature.json"; cp "$WORK/files" "$WORK/files.was"
printf '.github/workflows/ci.yml\n' > "$WORK/files"
st() { jq -cn --arg s "$1" --arg by "${2:-app[bot]}" --argjson id "${3:-1}" '{context: "standards / exact", state: $s, creator: $by, id: $id}'; }
# synced [JQ]: the App's sync pull request, changed by JQ.
synced() { jq '. + {title: "chore(ci): sync", user: {login: "app[bot]"}} | .head.ref = "chore/standards-sync" | .base.repo.default_branch = "develop"'"${1:+ | $1}" "$WORK/feature.json" > "$WORK/pr.json"; }
# asked ARGS...: whether the list asks a reviewer to read the workflow change.
asked() { run LEVEL=L0 "$@"; got items | jq 'any(.[]; .id == "workflow-reviewed")'; }
synced
same "an exact copy of the templates asks no reviewer" "$(asked STUB_STATUSES="$(st success)")" false
same "and its list is complete without a tick"    "$(res '[.complete, .open, (.roles | keys)]')" '[true,[],[]]'
same "App slug with [bot] too"                    "$(asked APP_SLUG='app[bot]' STUB_STATUSES="$(st success)")" false
same "no status, as after an agent's edit or a push: asked" "$(asked)" true
same "a failed status: asked"                     "$(asked STUB_STATUSES="$(st failure)")" true
same "the newest status counts: withdrawn, asked" "$(asked STUB_STATUSES="$(st success 'app[bot]' 1; st failure 'app[bot]' 2)")" true
same "a status by anyone else: asked"             "$(asked STUB_STATUSES="$(st success mallory)")" true
same "another context is not this one: asked"     "$(asked STUB_STATUSES="$(st success | sed 's/exact/render/')")" true
same "unreadable statuses: asked"                 "$(asked STUB_STATUSES_FAIL=1)" true
grep -q 'could not read the statuses' "$WORK/err" && ok "and warns" || bad "warns" "$(cat "$WORK/err")"
same "no App slug: asked"                         "$(asked APP_SLUG= STUB_STATUSES="$(st success)")" true
synced '.user.login = "mallory"'
same "a person's pull request on the sync branch: asked" "$(asked STUB_STATUSES="$(st success)")" true
synced '.base.ref = "main"'
same "a sync into another branch: asked"          "$(asked STUB_STATUSES="$(st success)")" true
synced '.head.ref = "feat/x"'
same "another branch: asked"                      "$(asked STUB_STATUSES="$(st success)")" true
same "and costs no statuses call"                 "$(grep -c '/statuses' "$WORK/calls" || true)" 0
synced
same "only an item that says so is left out"      "$(asked STUB_STATUSES="$(st success)" STUB_OVERRIDE=$'add: [{id: workflow-reviewed, text: Ours, levels: [L0], who: reviewer, mandatory: true}]')" true
cp "$WORK/feature.json" "$WORK/pr.json"; cp "$WORK/files.was" "$WORK/files"

# The comment's history: versions oldest first, each "by<TAB>type<TAB>file".
# v LOGIN TYPE FILE appends one (LOGIN empty: GitHub names no editor; FILE
# `-`: a deleted version); gql writes what GraphQL answers.
: > "$WORK/versions"
v() { local at; at="2026-12-19T10:$(printf '%02d' "$(wc -l < "$WORK/versions")"):00Z"
  jq -cn --arg by "$1" --arg t "$2" --arg at "$at" \
         --arg b "$([ "$3" = - ] || cat "$3")" --argjson del "$([ "$3" = - ] && echo true || echo false)" \
         '{by: $by, t: $t, at: $at, b: (if $del then null else $b end)}' >> "$WORK/versions"; }
gql() { jq -s --arg a "${GQL_AUTHOR:-app}" --arg t "${STUB_TREE:-t1}" '{data: {node: {author: {__typename: "Bot", login: $a},
                pullRequest: {commits: {nodes: [{commit: {tree: {oid: $t}}}]}}, body: (map(select(.b != null)) | last.b),
                userContentEdits: {pageInfo: {hasNextPage: false},
                  nodes: (if length == 1 then [] else reverse | map({createdAt: .at, editedAt: .at, deletedAt: (if .b == null then .at else null end),
                    editor: (if .by == "" then null else {__typename: .t, login: .by} end), diff: .b}) end)}}}}' "$WORK/versions" > "$WORK/gql"; }
# tick FROM TO ID... / untick: a person's edit of the body.
tick()   { local f="$1" t="$2"; shift 2; cp "$f" "$t"; for i in "$@"; do sed -i.bak "s/^- \[ \] \(.*<!-- item:$i -->\)\$/- [x] \1/" "$t"; done; }
untick() { local f="$1" t="$2"; shift 2; cp "$f" "$t"; for i in "$@"; do sed -i.bak "s/^- \[x\] \(.*<!-- item:$i -->\)\$/- [ ] \1/" "$t"; done; }
# app: what the App wrote, sticky marker and all, from the last run.
app() { { printf '<!-- dodi-sticky: pr-checklist -->\n\n'; cat "$(got body-path)"; } > "$1"; }
# graded RUN-ARGS...: run against the versions so far.
graded() { gql; run COMMENT_ID=1 "$@"; }  # GQL_AUTHOR: the comment's author
sections() { "$TASKS" parse < "$(got body-path)" | jq -c 'map_values(.checked) | with_entries(select(.key | test("submit|reopen|smoke")))'; }

echo "grade: submit"
run; app "$WORK/c0"
: > "$WORK/versions"; v app Bot "$WORK/c0"
graded
same "a comment never edited is its own baseline: nothing to write" "$(got changed)/$(res .history)" 'false/true'
tick "$WORK/c0" "$WORK/c1" smoke-fresh; v alice User "$WORK/c1"
graded
same "a tick on an item writes nothing and counts for nothing" "$(got changed)/$(res '[.ticked, .roles.author.submitted]')" 'false/[5,false]'
tick "$WORK/c1" "$WORK/c2" submit-author; v alice User "$WORK/c2"
graded
b=$(got body-path)
same "the author's submit freezes the section"    "$(got changed)/$(res '[.ticked, .open, .roles.author]')" \
  'true/[6,["smoke-opened"],{"items":["smoke-fresh"],"submitted":true,"submitted_by":"alice","submitted_at":"2026-12-19T10:02:00Z"}]'
grep -q '^\*\*Author\*\* · submitted by @alice on 2026-12-19 10:02 UTC$' "$b" && grep -q '^- ✓ Smoke evidence' "$b" && grep -q 'item:reopen-author' "$b" \
  && ok "rendered as text, with who, when and a Reopen box" || bad "frozen render" "$(cat "$b")"
same "the frozen items are no longer boxes"       "$(sections)" '{"reopen-author":false,"smoke-opened":false,"submit-reviewer":false}'
app "$WORK/c3"; v app Bot "$WORK/c3"
graded
same "the frozen section holds across runs"        "$(got changed)/$(res .roles.author.submitted_by)" 'false/"alice"'

echo "grade: who submits"
reset() { : > "$WORK/versions"; v app Bot "$WORK/c0"; }
reset; tick "$WORK/c0" "$WORK/c1" smoke-fresh submit-author; v bob User "$WORK/c1"
graded
b=$(got body-path)
same "a reviewer's submit for the author is undone" "$(got changed)/$(res .roles.author.submitted)/$(sections | jq -c '{"submit-author", "smoke-fresh"}')" 'true/false/{"submit-author":false,"smoke-fresh":true}'
grep -q "^> Undone: @bob's submit for the author section: only the author of the pull request submits it\.$" "$b" && ok "with a note naming who and why" || bad "note" "$(cat "$b")"
reset; tick "$WORK/c0" "$WORK/c1" submit-author; v ALICE User "$WORK/c1"
graded
same "logins compare without case"                "$(res .roles.author.submitted)" true
reset; tick "$WORK/c0" "$WORK/c1" smoke-opened submit-reviewer; v carol User "$WORK/c1"
graded
same "a review team member submits the reviewer's section" "$(res '[.roles.reviewer.submitted_by, .complete]')" '["carol",false]'
grep -q '/orgs/o/teams/review-web/memberships/carol' "$WORK/calls" && ok "membership is read for the team" || bad "membership read" "$(cat "$WORK/calls")"
reset; tick "$WORK/c0" "$WORK/c1" submit-reviewer; v dave User "$WORK/c1"
graded
same "someone outside the team is refused"        "$(res .roles.reviewer.submitted)/$(grep -c 'only a member of @o/review-web submits it' "$(got body-path)")" 'false/1'
reset; tick "$WORK/c0" "$WORK/c1" submit-reviewer; v alice User "$WORK/c1"
graded STUB_MEMBERS='alice carol'
same "the author is refused for the reviewer, even in the team" "$(res .roles.reviewer.submitted)/$(grep -c "the author does not submit the reviewer's section" "$(got body-path)")" 'false/1'
reset; tick "$WORK/c0" "$WORK/c1" submit-reviewer; v carol User "$WORK/c1"
graded STUB_MEMBERS_FAIL=1
same "an unreadable membership refuses, and says why" "$(res .roles.reviewer.submitted)/$(grep -c 'Members: read' "$(got body-path)")" 'false/1'
graded PROPERTIES='{}'
same "with no team, anyone but the author submits" "$(res .roles.reviewer.submitted_by)" '"carol"'
graded PROPERTIES='{"review_team":"Not A Slug!"}'
same "a team value that is no slug refuses everyone" "$(res .roles.reviewer.submitted)" false
graded PROPERTIES='' STUB_PROPS='{"review_team":"review-web"}'
same "with no payload properties, the repository's are read" "$(res .roles.reviewer.submitted)/$(grep -c '^api /repos/o/r --jq' "$WORK/calls")" 'true/1'
reset; tick "$WORK/c0" "$WORK/c1" submit-reviewer; v carol User "$WORK/c1"
graded MEMBERS=false STUB_WRITERS='carol'
same "without Members: read, a writer who is not the author submits" "$(res .roles.reviewer.submitted_by)/$(grep -c "^> Accepted: @carol's submit for the reviewer section on write access" "$(got body-path)")" '"carol"/1'
grep -q memberships "$WORK/calls" && bad "no membership read without Members: read" "$(cat "$WORK/calls")" || ok "and no membership is read"
graded MEMBERS=false STUB_WRITERS='dave'
same "without Members: read, a reader is refused" "$(res .roles.reviewer.submitted)/$(grep -c 'only someone with write access' "$(got body-path)")" 'false/1'
reset; tick "$WORK/c0" "$WORK/c1" submit-author; v other-app Bot "$WORK/c1"
graded
same "a bot's submit is undone"                    "$(res .roles.author.submitted)/$(grep -c 'a bot does not submit' "$(got body-path)")" 'false/1'
reset; tick "$WORK/c0" "$WORK/c1" submit-author; v '' User "$WORK/c1"
graded
same "a submit with no editor GitHub can name asks for a new tick" "$(res .roles.author.submitted)/$(grep -c 'does not say who ticked it. Tick it again' "$(got body-path)")" 'false/1'

echo "grade: dropped runs and later edits"
# alice ticks and submits, then bob ticks his item: only the last run happens.
reset; tick "$WORK/c0" "$WORK/c1" smoke-fresh; v alice User "$WORK/c1"
tick "$WORK/c1" "$WORK/c2" submit-author; v alice User "$WORK/c2"
tick "$WORK/c2" "$WORK/c3" smoke-opened; v bob User "$WORK/c3"
graded
same "a dropped run's submit is graded by the next run" "$(res '[.roles.author.submitted_by, .roles.author.submitted_at]')/$(sections | jq -c '{"smoke-opened"}')" '["alice","2026-12-19T10:02:00Z"]/{"smoke-opened":true}'
reset; tick "$WORK/c0" "$WORK/c1" smoke-fresh submit-author; v alice User "$WORK/c1"
untick "$WORK/c1" "$WORK/c2" smoke-fresh; v bob User "$WORK/c2"
graded
same "the section is submitted as it stood at the submit" "$(res '[.ticked, .roles.author.submitted]')" '[6,true]'
reset; tick "$WORK/c0" "$WORK/c1" submit-author; v bob User "$WORK/c1"
tick "$WORK/c1" "$WORK/c2" smoke-fresh; v alice User "$WORK/c2"
graded
same "an edit after another's submit does not make it the editor's" "$(res .roles.author.submitted)" false
reset; tick "$WORK/c0" "$WORK/c1" submit-author; v alice User "$WORK/c1"
untick "$WORK/c1" "$WORK/c2" submit-author; v alice User "$WORK/c2"
tick "$WORK/c2" "$WORK/c3" smoke-fresh submit-author; v alice User "$WORK/c3"
graded
same "the last submit counts"                     "$(res '[.roles.author.submitted_at, .ticked]')" '["2026-12-19T10:03:00Z",6]'
reset; tick "$WORK/c0" "$WORK/c1" smoke-fresh; v alice User "$WORK/c1"; v bob User -
tick "$WORK/c1" "$WORK/c3" submit-author; v alice User "$WORK/c3"
graded
same "a submit after a deleted version asks for a new tick" "$(res .roles.author.submitted)/$(grep -c 'Tick it again' "$(got body-path)")" 'false/1'

echo "grade: reopen"
reset; tick "$WORK/c0" "$WORK/c1" smoke-fresh submit-author; v alice User "$WORK/c1"
graded; app "$WORK/c2"; v app Bot "$WORK/c2"
tick "$WORK/c2" "$WORK/c3" reopen-author; v bob User "$WORK/c3"
graded
b=$(got body-path)
same "reopen gives the boxes back as they were"   "$(res .roles.author.submitted)/$(sections | jq -c '{"smoke-fresh", "submit-author"}')" 'false/{"smoke-fresh":true,"submit-author":false}'
grep -q '^> Reopened: the author section, by @bob\.$' "$b" && ok "and says who reopened it" || bad "reopen note" "$(cat "$b")"
app "$WORK/c4"; v app Bot "$WORK/c4"
tick "$WORK/c4" "$WORK/c5" submit-author; v alice User "$WORK/c5"
graded
same "and the author submits again"               "$(res .roles.author.submitted_at)" '"2026-12-19T10:05:00Z"'
reset; tick "$WORK/c0" "$WORK/c1" smoke-fresh submit-author; v alice User "$WORK/c1"
graded; app "$WORK/c2"; v app Bot "$WORK/c2"
cp "$WORK/files" "$WORK/files.keep"; printf 'apps/web/.env.example\n' >> "$WORK/files"
graded
same "a section that gains an item reopens"       "$(res .roles.author.submitted)/$(grep -c 'gained env-documented since it was submitted' "$(got body-path)")" 'false/1'
mv "$WORK/files.keep" "$WORK/files"
reset; tick "$WORK/c0" "$WORK/c1" smoke-fresh submit-author; v alice User "$WORK/c1"
graded; app "$WORK/c2"; v app Bot "$WORK/c2"
graded
same "the same tree keeps the submission (a squash)" "$(res .roles.author.submitted)/$(got changed)" 'true/false'
STUB_TREE=t2 graded
same "a push to another tree reopens the section" "$(res .roles.author.submitted)/$(grep -c 'because the code changed since it was submitted' "$(got body-path)")" 'false/1'
reset; tick "$WORK/c0" "$WORK/c1" submit-author; v alice User "$WORK/c1"
STUB_TREE=t2 graded
same "a submit the head moved under is undone" "$(res .roles.author.submitted)/$(grep -c 'because the code changed after this list was last written' "$(got body-path)")" 'false/1'
grep -q '"tree":"t2"' "$(got body-path)" && ok "and the list is written at the new tree" || bad "state tree" "$(grep checklist-state "$(got body-path)")"

echo "grade: what a person cannot change"
reset; tick "$WORK/c0" "$WORK/c1" smoke-fresh submit-author; v alice User "$WORK/c1"
graded; app "$WORK/c2"; v app Bot "$WORK/c2"
sed 's/"submitted":{"author":{"by":"alice"/"submitted":{"reviewer":{"by":"carol","at":"2026-12-19T09:00:00Z","items":{"smoke-opened":true}},"author":{"by":"alice"/' "$WORK/c2" > "$WORK/c3"
v alice User "$WORK/c3"
graded
same "a state line forged in the comment counts for nothing" "$(got changed)/$(res .roles.reviewer.submitted)" 'true/false'
untick "$WORK/c2" "$WORK/c3" checks-green; v bob User "$WORK/c3"
graded
same "a script's box unticked by hand is ticked again" "$(got changed)/$("$TASKS" parse < "$(got body-path)" | jq -r '."checks-green".checked')" 'true/true'
graded STUB_RUNS_FAIL=1
same "an unknown fact keeps the App's state, not the edit's" "$("$TASKS" parse < "$(got body-path)" | jq -r '."checks-green".checked')/$(res .ticked)" 'true/6'
graded STUB_RUNS='["failure"]'
same "a fact that turned false unticks the App's box" "$("$TASKS" parse < "$(got body-path)" | jq -r '."checks-green".checked')/$(res .ticked)" 'false/5'
reset; tick "$WORK/c0" "$WORK/c1" submit-author; v bob User "$WORK/c1"
graded; app "$WORK/c2"; v app Bot "$WORK/c2"; cp "$WORK/c2" "$WORK/c3"; printf '> A note of my own\n' >> "$WORK/c3"; v alice User "$WORK/c3"
graded
same "the next run drops an old note and a person's quote line" "$(got changed)/$(grep -c '^> ' "$(got body-path)")" 'true/0'
: > "$WORK/versions"; v alice User "$WORK/c0"; v app Bot "$WORK/c0"; tick "$WORK/c0" "$WORK/c1" submit-author; v alice User "$WORK/c1"
graded
same "the baseline is the App's newest version, whoever edited first" "$(res '[.history, .roles.author.submitted]')" '[true,true]'
reset; sed 's/The reviewer opened the smoke report/Nothing to see/' "$WORK/c0" > "$WORK/c1"; printf -- '- [x] Injected <!-- item:injected -->\n' >> "$WORK/c1"; v bob User "$WORK/c1"
graded
same "a text edit and an added item are rendered away" "$(got changed)/$(grep -c 'Nothing to see\|Injected' "$(got body-path)")" 'true/0'
reset; tick "$WORK/c0" "$WORK/c1" smoke-fresh submit-author; sed -i.bak 's/$/\r/' "$WORK/c1"; v alice User "$WORK/c1"
graded
same "a web tick with CRLF line ends is read"     "$(res .roles.author.submitted_by)" '"alice"'
reset; sed 's/$/\r/' "$WORK/c0" > "$WORK/c1"; v alice User "$WORK/c1"
graded
same "CRLF line ends alone write nothing"         "$(got changed)" false

echo "grade: no history"
reset; tick "$WORK/c0" "$WORK/c1" submit-author; v alice User "$WORK/c1"
GQL_AUTHOR=github-actions graded
same "another bot's comment is not the checklist" "$(got changed)/$(res '[.history, .roles.author.submitted]')" 'false/[false,false]'
grep -q 'not written by the App (app)' "$WORK/err" && ok "and warns" || bad "warns" "$(cat "$WORK/err")"
GQL_AUTHOR='app[bot]' graded
same "the App's login with [bot] is the App"      "$(res .roles.author.submitted)" true
reset; tick "$WORK/c0" "$WORK/c1" smoke-fresh submit-author; v alice User "$WORK/c1"
graded STUB_HISTORY_FAIL=1
same "an unreadable history writes nothing and counts no submission" "$(got changed)/$(res '[.history, .roles.author.submitted, .ticked]')" 'false/[false,false,5]'
grep -q 'edit history could not be read' "$WORK/err" && ok "and warns" || bad "warns" "$(cat "$WORK/err")"
: > "$WORK/versions"; v alice User "$WORK/c1"; v alice User "$WORK/c1"
graded
same "a history with no version by the App starts every section again" "$(got changed)/$(res '[.history, .roles.author.submitted]')/$(grep -c '^> Started again' "$(got body-path)")" 'true/[false,false]/1'
grep -q 'starts open again' "$WORK/err" && ok "and warns" || bad "warns" "$(cat "$WORK/err")"
reset; tick "$WORK/c0" "$WORK/c1" smoke-fresh submit-author; v alice User "$WORK/c1"
graded; app "$WORK/c2"; : > "$WORK/versions"; v app Bot -; v alice User "$WORK/c1"; v app Bot -
cp "$WORK/c2" "$WORK/c3"; v alice User "$WORK/c3"
graded
same "a deleted baseline starts every section again" "$(got changed)/$(res '[.history, .roles.author.submitted]')" 'true/[false,false]'
reset; tick "$WORK/c0" "$WORK/c1" submit-author; v alice User "$WORK/c1"
tick "$WORK/c1" "$WORK/live" smoke-fresh
graded STUB_LIVE="$WORK/live"
same "an edit made while the run graded is left to its own run" "$(got changed)" false
graded
same "and with none, the run writes"               "$(got changed)" true

echo "pins"
zv=$(yq -r '.inputs."yq-version".default' "$HERE/../zavet-check/action.yml")
same "the yq pin is zavet-check's"               "$(yq -r '.inputs."yq-version".default' "$HERE/action.yml")" "$zv"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
