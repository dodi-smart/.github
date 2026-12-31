#!/usr/bin/env bash
# Assert the factory's deterministic steps: the autonomy ladder, branch names,
# the guarded push, and the fix loop's next step. `gh` is a stub that answers
# from files, and the push runs in throwaway git repos.
# shellcheck disable=SC2016
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
F="$HERE/factory.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/factory-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }
expect() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
val() { sed -n "s/^$1=//p" "$WORK/out" | tail -n 1; }

# 1. The ladder. Unset and unknown values are always draft.
tier() { : > "$WORK/out"; GITHUB_OUTPUT="$WORK/out" bash "$F" tier "$@" >/dev/null; val tier; }
expect "Autonomous Low/Low merges"            test "$(tier Autonomous Low Low)" = merge
expect "Autonomous Low/Medium is ready"       test "$(tier Autonomous Low Medium)" = ready
expect "Autonomous Medium/Low is ready"       test "$(tier Autonomous Medium Low)" = ready
expect "Autonomous Medium/Medium is ready"    test "$(tier Autonomous Medium Medium)" = ready
expect "Autonomous High risk is draft"        test "$(tier Autonomous High Low)" = draft
expect "Autonomous Critical risk is draft"    test "$(tier Autonomous Critical Low)" = draft
expect "Autonomous High effort is draft"      test "$(tier Autonomous Low High)" = draft
expect "Supervised Low/Low is draft"          test "$(tier Supervised Low Low)" = draft
expect "Human only is draft"                  test "$(tier 'Human only' Low Low)" = draft
expect "an unset risk is draft"               test "$(tier Autonomous '' Low)" = draft
expect "an unset mode is draft"               test "$(tier '' Low Low)" = draft

# 2. Branch names.
br() { : > "$WORK/out"; GITHUB_OUTPUT="$WORK/out" bash "$F" branch "$@" >/dev/null; val branch; }
expect "a bug is fix/<n>-<slug>"              test "$(br Bug 12 'Login fails on Safari!')" = fix/12-login-fails-on-safari
expect "a feature is feat/"                   test "$(br Feature 7 'Add CSV export')" = feat/7-add-csv-export
expect "an improvement is feat/"              test "$(br Improvement 7 'x')" = feat/7-x
expect "no type is chore/"                    test "$(br '' 3 'Tidy')" = chore/3-tidy
expect "never claude/"                        bash -c '! printf %s "$1" | grep -q ^claude' _ "$(br Task 1 a)"
expect "the slug is cut at 40 chars, with no trailing dash" \
  test "$(br Bug 1 'aaaaaaaaaa bbbbbbbbbb cccccccccc dddddd eeeeeeeeee')" = fix/1-aaaaaaaaaa-bbbbbbbbbb-cccccccccc-dddddd
expect "a title with nothing usable still names a branch" test "$(br Bug 9 '!!!')" = fix/9-issue

# 3. Push. A bare origin, a branch, and the agent's commits on top.
AGENT='41898282+claude[bot]@users.noreply.github.com'
repo() {   # repo ROUND-0-HOLDOUT? -> leaves $WORK/r on branch feat/1-x, BASE set
  rm -rf "$WORK/r" "$WORK/origin.git"
  git init -q --bare -b main "$WORK/origin.git"
  git clone -q "$WORK/origin.git" "$WORK/r" 2>/dev/null
  git -C "$WORK/r" config user.name t; git -C "$WORK/r" config user.email t@example.com
  git -C "$WORK/r" commit -q --allow-empty -m init
  git -C "$WORK/r" push -q origin main
  git -C "$WORK/r" checkout -q -b feat/1-x
  BASE="$(git -C "$WORK/r" rev-parse HEAD)"
}
commit() {  # commit EMAIL FILE [SUBJECT] [TRAILERS]: TRAILERS is a paragraph of its own
  mkdir -p "$(dirname "$WORK/r/$2")"; echo "$RANDOM" >> "$WORK/r/$2"
  git -C "$WORK/r" add -A
  git -C "$WORK/r" -c user.name=a -c "user.email=$1" commit -q -m "${3:-wip $2}" ${4:+-m "$4"}
}
push() {   # push ROUND [SUBJECT]
  : > "$WORK/out"
  ( cd "$WORK/r" && env -i PATH="${TOKEN:+$WORK/tokbin:}$PATH" HOME="$WORK" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
      BASE_SHA="$BASE" ROUND="$1" MAX_ROUNDS=3 HEAD_REF=feat/1-x REPO=o/r APP_TOKEN="${TOKEN:-}" ISSUE=1 \
      SUBJECT="${2:-}" AGENT_EMAILS='' GITHUB_OUTPUT="$WORK/out" bash "$F" push ) > "$WORK/log" 2>&1
}
msg() { git -C "$WORK/r" log -1 --format=%B; }

repo; commit "$AGENT" src/a.ts; commit "$AGENT" test/a.test.ts
mkdir -p "$WORK/r/.factory/holdout.d"; printf 'test/a.test.ts\n' > "$WORK/r/.factory/holdout.d/1"
git -C "$WORK/r" add -A; git -C "$WORK/r" -c user.name=a -c "user.email=$AGENT" commit -q -m 'list holdout'
push 0 'feat(export): add csv export'
expect "round 0 is one commit"                test "$(git -C "$WORK/r" rev-list --count "$BASE..HEAD")" = 1
expect "with the validated subject"           test "$(git -C "$WORK/r" log -1 --format=%s)" = 'feat(export): add csv export'
expect "and the round and issue trailers"     bash -c 'grep -q "^Factory-Round: 0$" <<<"$1" && grep -q "^Factory-Issue: 1$" <<<"$1"' _ "$(msg)"
expect "authored as the factory identity"     test "$(git -C "$WORK/r" log -1 --format='%an <%ae>')" = "claude[bot] <$AGENT>"

expect "round 0 may write the holdout"        bash -c '! grep -q "holdout" "$1"' _ "$WORK/out"
expect "with no App token it stops before any push" test "$(val refused)" = 'GH_APP_CLIENT_ID is not set, and a GITHUB_TOKEN push starts no checks'

# With a token round 0 is pushed through push-round's clean-git.sh, whose test
# covers the rest.
"$HERE/../push-round/__fixtures__/git-to-origin.sh" "$WORK/tokbin" "$WORK/origin.git"
repo; commit "$AGENT" src/a.ts
for h in post-commit reference-transaction pre-push; do
  printf '#!/bin/sh\necho "%s ${APP_TOKEN:-none}" >> %q\n' "$h" "$WORK/ran" > "$WORK/r/.git/hooks/$h"; chmod +x "$WORK/r/.git/hooks/$h"
done
TOKEN=tok push 0 'feat: add a thing'
expect "round 0 is pushed with a token"       test "$(git -C "$WORK/origin.git" rev-parse feat/1-x)" = "$(git -C "$WORK/r" rev-parse HEAD)"
expect "and none of the checkout's hooks ran" test ! -e "$WORK/ran"
repo; commit "$AGENT" src/a.ts; git -C "$WORK/origin.git" branch feat/1-x main
TOKEN=tok push 0 'feat: add a thing'
expect "a branch that exists is refused"      test "$(val refused)" = 'branch feat/1-x already exists'
repo; commit "$AGENT" src/a.ts; mv "$WORK/origin.git" "$WORK/gone.git"
TOKEN=tok push 0 'feat: add a thing'
expect "a remote that cannot be read fails"   bash -c '! grep -q "^pushed=true" "$1" && ! grep -q "^refused=" "$1"' _ "$WORK/out"
mv "$WORK/gone.git" "$WORK/origin.git"

# Round 0 passes push-round's test-weakening guard too. Its own issue's list
# is the one gate file it may write; another issue's list, or a deleted test,
# refuses the round before anything is squashed or pushed.
repo; commit "$AGENT" src/a.ts; commit "$AGENT" .factory/holdout.d/2
push 0 'feat: x'
expect "round 0 may not write another issue's holdout list" \
  test "$(val refused)" = 'a round may not weaken a test or touch a gate file: .factory/holdout.d/2: touches a gate file'
expect "and is not squashed"                  test "$(git -C "$WORK/r" rev-list --count "$BASE..HEAD")" = 2
repo; commit t@example.com test/a.test.ts 'a test a person wrote'
BASE="$(git -C "$WORK/r" rev-parse HEAD)"
git -C "$WORK/r" rm -q test/a.test.ts; git -C "$WORK/r" -c user.name=a -c "user.email=$AGENT" commit -q -m 'drop it'
push 0 'feat: x'
expect "round 0 may not delete a test"        test "$(val refused)" = 'a round may not weaken a test or touch a gate file: test/a.test.ts: deletes a test file'
repo; commit "$AGENT" .github/workflows/ci.yml
push 0 'ci: x'
expect "round 0 may not touch a workflow"     test "$(val refused)" = 'a round may not weaken a test or touch a gate file: .github/workflows/ci.yml: touches a gate file'

# The agent's own trailers survive the squash, after the round's; the ones the
# loop counts do not.
trailers() { git -C "$WORK/r" log -1 --format='%(trailers:only,unfold)' | sed '/^$/d'; }
repo
commit "$AGENT" src/a.ts 'feat: a' $'Decision: D-12\nCo-Authored-By: A <a@example.com>'
commit "$AGENT" src/b.ts 'feat: b' 'Decision: D-12'
push 0 'feat: ab'
expect "a trailer the agent wrote is kept after the round's, once though two commits carried it" \
  test "$(trailers)" = $'Factory-Round: 0\nFactory-Issue: 1\nDecision: D-12\nCo-Authored-By: A <a@example.com>'
expect "and git parses it as part of the one trailer block" \
  test "$(msg | git interpret-trailers --parse | grep -c '^Decision: D-12$')" = 1
repo
commit "$AGENT" src/a.ts 'feat: a' $'Factory-Round: 7\nFactory-Issue: 99\nDecision: D-3'
commit "$AGENT" src/b.ts 'feat: b' $'factory-round : 8\nDecision: D-4'
push 0 'feat: ab'
expect "a forged round or issue trailer is dropped" \
  test "$(trailers)" = $'Factory-Round: 0\nFactory-Issue: 1\nDecision: D-3\nDecision: D-4'
expect "and no forged value is anywhere in the message" \
  bash -c '! grep -qE "Factory-Round: 7|99|round : 8" <<<"$1"' _ "$(msg)"

repo; commit "$AGENT" src/a.ts 'not conventional'
push 0 'Add the thing'
expect "a subject that is not conventional falls back to the agent's" test "$(git -C "$WORK/r" log -1 --format=%s)" = 'not conventional'

repo; commit 'person@example.com' src/a.ts
push 0 'feat: x'
expect "a person's commit is refused"         test "$(val refused)" = 'a commit carries another author: person@example.com'

repo
push 0 'feat: x'
expect "no commits is no push"                test "$(val refused)" = 'the agent committed nothing'

# Every round-0 refusal leaves push-round's metadata-only record too, with the
# same kinds and rule ids, as round 0. issue-implement keeps it on the issue.
rec0() { val record | sed -n 's/^<!-- dodi-factory:refusal \(.*\) -->$/\1/p'; }
expect "record: no commits is no refusal and no record" test -z "$(val record)"
repo; commit "$AGENT" .github/workflows/ci.yml; commit "$AGENT" .factory/holdout.d/2
push 0 'ci: x'
expect "record: a guard refusal names the rule, as round 0" \
  test "$(rec0)" = '{"v":1,"kind":"guard","round":0,"rules":{"touches_gate_file":2},"findings":2}'
expect "record: and no path"                       bash -c '! grep -qE "workflows|holdout" <<<"$1"' _ "$(val record)"
repo; commit 'person@example.com' src/a.ts
push 0 'feat: x'
expect "record: an author refusal"                 test "$(rec0 | jq -r .kind)" = author
repo; commit "$AGENT" src/a.ts
push 0 'feat: x'
expect "record: a missing token is recorded too"   test "$(rec0 | jq -r .kind)" = token

# Fix rounds go through actions/push-round. `holdout` turns the issue's list as
# round 0 wrote it into push-round's refuse-paths, and push-round's own check
# refuses. ISSUE is the PR's issue; the list is .factory/holdout.d/<issue>.
holdout_repo() {
  repo
  mkdir -p "$WORK/r/.factory/holdout.d" "$WORK/r/test"
  printf '# holdout\ntest/a.test.ts\ntest/b(1).test.ts\n' > "$WORK/r/.factory/holdout.d/1"
  echo t > "$WORK/r/test/a.test.ts"; echo t > "$WORK/r/test/b(1).test.ts"
  git -C "$WORK/r" add -A; git -C "$WORK/r" -c user.name=a -c "user.email=$AGENT" commit -q -m 'feat: x'
  BASE="$(git -C "$WORK/r" rev-parse HEAD)"
}
ROUND_SH="$HERE/../push-round/round.sh"
round() {  # round [ISSUE] -> refused (empty when the round is ready); ISSUE defaults to 1
  : > "$WORK/out"
  paths=$(cd "$WORK/r" && BASE_SHA="$BASE" ISSUE="${1-1}" GITHUB_OUTPUT=/dev/null bash "$F" holdout | sed -n 's/^refuse-paths=//p')
  ( cd "$WORK/r" && env -i PATH="$PATH" HOME="$WORK" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
      BASE_SHA="$BASE" ROUNDS=0 MAX_ROUNDS=3 ALLOWED=true AGENT_EMAILS="$AGENT" \
      AUTHOR_NAME='claude[bot]' AUTHOR_EMAIL="$AGENT" REFUSE_PATHS="$paths" \
      HEAD_REF=feat/1-x GITHUB_OUTPUT="$WORK/out" bash "$ROUND_SH" check ) > "$WORK/log" 2>&1
  val refused
}
holdout_repo; commit "$AGENT" src/a.ts 'fix: make the test pass'
expect "a fix round that leaves the holdout alone is ready" test -z "$(round)"
expect "and push-round says so"               grep -qx 'ready=true' "$WORK/out"
holdout_repo; commit "$AGENT" test/a.test.ts 'fix: relax the test'
expect "a fix round that edits a holdout test is refused" grep -q 'test/a.test.ts' <<<"$(round)"
holdout_repo; git -C "$WORK/r" rm -q 'test/b(1).test.ts'; git -C "$WORK/r" -c user.name=a -c "user.email=$AGENT" commit -q -m 'fix: drop it'
expect "deleting a holdout test is refused, with ( ) read literally" grep -qF 'test/b(1).test.ts' <<<"$(round)"
holdout_repo; commit "$AGENT" .factory/holdout.d/1 'fix: shorter list'
expect "editing the holdout list is refused"  grep -q '.factory/holdout.d/1' <<<"$(round)"
# The list is read from the commit itself, and a list that cannot be read fails.
holdout_repo; commit "$AGENT" test/a.test.ts 'fix: relax the test'
git -C "$WORK/r" replace "$BASE" "$(git -C "$WORK/r" rev-parse "$BASE^")"
expect "the list is seen past a replace ref"  grep -q 'test/a.test.ts' <<<"$(round)"
expect "a base that cannot be read fails"     bash -c 'cd "$1" && ! BASE_SHA=deadbeef ISSUE=1 GITHUB_OUTPUT=/dev/null bash "$2" holdout' _ "$WORK/r" "$F"
holdout_repo; commit "$AGENT" test/a.test.tsx 'fix: a sibling'
expect "a file that only starts like a holdout path is not refused" test -z "$(round)"
repo; commit "$AGENT" src/a.ts
expect "with no holdout list only the list itself is guarded" test -z "$(round)"

# One list per issue: another issue's list, and the tests it names, are not this
# PR's to keep. They sit in the same tree once its PR has merged.
holdout_repo
printf 'test/c.test.ts\n' > "$WORK/r/.factory/holdout.d/2"; echo t > "$WORK/r/test/c.test.ts"
git -C "$WORK/r" add -A; git -C "$WORK/r" -c user.name=a -c "user.email=$AGENT" commit -q -m 'feat: y'
BASE="$(git -C "$WORK/r" rev-parse HEAD)"
commit "$AGENT" test/c.test.ts 'fix: another issue test'
expect "another issue's holdout test is not guarded"       test -z "$(round)"
# Every list is a gate file to a fix round, though: push-round's guard
# refuses any change under .factory/, whoever's list it is.
commit "$AGENT" .factory/holdout.d/2 'fix: another issue list'
expect "another issue's list is not a holdout path, but the guard refuses it" \
  test "$(round)" = 'a round may not weaken a test or touch a gate file: .factory/holdout.d/2: touches a gate file'
expect "but it is that issue's own"                        grep -q 'test/c.test.ts' <<<"$(round 2)"

# A PR opened before the lists moved has no holdout.d/<issue>. Its round 0 added
# its entries to the shared .factory/holdout, which also holds older PRs'.
legacy_repo() {  # legacy_repo ROUND0-ISSUE
  repo
  mkdir -p "$WORK/r/.factory" "$WORK/r/test"
  printf 'test/old.test.ts\n' > "$WORK/r/.factory/holdout"; echo t > "$WORK/r/test/old.test.ts"
  git -C "$WORK/r" add -A; git -C "$WORK/r" -c user.name=a -c "user.email=$AGENT" commit -q -m 'feat: older'
  printf '# mine\ntest/a.test.ts\n' >> "$WORK/r/.factory/holdout"; echo t > "$WORK/r/test/a.test.ts"
  git -C "$WORK/r" add -A
  git -C "$WORK/r" -c user.name=a -c "user.email=$AGENT" commit -q -m 'feat: x' -m "Factory-Round: 0
Factory-Issue: $1"
  BASE="$(git -C "$WORK/r" rev-parse HEAD)"
}
legacy_repo 1; commit "$AGENT" test/a.test.ts 'fix: relax'
expect "legacy: an entry this PR's round 0 added is guarded"  grep -q 'test/a.test.ts' <<<"$(round)"
legacy_repo 1; commit "$AGENT" test/old.test.ts 'fix: relax'
expect "legacy: an older PR's entry is not"                   test -z "$(round)"
legacy_repo 1; commit "$AGENT" .factory/holdout 'fix: shorter list'
expect "legacy: the old list itself is guarded"               grep -q '.factory/holdout' <<<"$(round)"
legacy_repo 12; commit "$AGENT" test/a.test.ts 'fix: relax'
expect "legacy: another issue's round 0 does not match (1 vs 12)" test -z "$(round)"
legacy_repo 12; commit "$AGENT" .factory/holdout 'fix: shorter list'
expect "legacy: with no round 0 of its own only the old list is guarded" grep -q '.factory/holdout' <<<"$(round)"
legacy_repo 12; commit "$AGENT" test/a.test.ts 'fix: relax'
expect "legacy: issue 12 does guard its own entry"            grep -q 'test/a.test.ts' <<<"$(round 12)"

# A merge round may not hand-resolve a lockfile either.
holdout_repo
mrp=$(cd "$WORK/r" && BASE_SHA="$BASE" ISSUE=1 GITHUB_OUTPUT=/dev/null bash "$F" holdout | sed -n 's/^merge-refuse-paths=//p')
expect "merge-refuse-paths holds the holdout test"    grep -qE "$mrp" <<<"test/a.test.ts"
expect "and a lockfile, in any directory"             bash -c 'grep -qE "$1" <<<"package-lock.json" && grep -qE "$1" <<<"app/bun.lock"' _ "$mrp"
expect "but not ordinary source"                      bash -c '! grep -qE "$1" <<<"src/a.ts"' _ "$mrp"

# A PR a person labelled has no issue and no list to find.
holdout_repo; commit "$AGENT" test/a.test.ts 'fix: relax'
expect "with no issue the list's tests are not guarded"       test -z "$(round '')"
holdout_repo; commit "$AGENT" .factory/holdout 'fix: write the old list'
expect "with no issue the old list is guarded"                grep -q '.factory/holdout' <<<"$(round '')"

# 4. decide. The stub answers each API path from a file under $WORK/api.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
# gh api [flags] PATH [--jq EXPR]: print the canned body for PATH through jq.
path=''; jqx='.'
while [ $# -gt 0 ]; do
  case "$1" in
    api) ;;
    --input) req=$(cat); [[ "$req" = *'checkRuns('* ]] && path=graphql-suites; shift ;;
    --jq) jqx="$2"; shift ;;
    -f|-F) [ "${2%%=*}" = n ] && path="graphql-issue"
           case "$2" in
             query=mutation*)               path="graphql-mutation"; printf '%s\n' "${2#query=}" >> "$STUB_API/mutations.log" ;;
             query=*'issueFields('*)        path="graphql-fields" ;;
             query=*'issues(states'*)       path="graphql-issues" ;;
             query=*'pullRequests(states'*) path="graphql-prs" ;;
           esac; shift ;;
    --paginate) ;;
    graphql) path=graphql ;;
    *) [ -z "$path" ] && path="$1" ;;
  esac
  shift
done
[ "$path" = graphql ] && path=graphql-issue
# A batch of check suites by node id (CS_<id>), answered from the same files as the
# REST reads, cut to the page sizes the query asks for. A suite or a note with no
# file fails the whole query, as an id GitHub cannot resolve does.
if [ "$path" = graphql-suites ]; then
  ids=$(jq -r '.variables.ids[] | ltrimstr("CS_")' <<<"$req")
  printf '%s\n' "graphql-suites $(tr '\n' ' ' <<<"$ids")" >> "$STUB_API/.calls"
  if [ -f "$STUB_API/graphql-suites" ]; then cat "$STUB_API/graphql-suites"; exit 0; fi
  read -r jobs notes < <(jq -r '.query | [capture("checkRuns\\(first:(?<n>[0-9]+), filterBy:\\{checkType:LATEST\\}").n,
    capture("annotations\\(first:(?<n>[0-9]+)").n] | @tsv' <<<"$req")
  [ -n "$notes" ] && [ "$(wc -w <<<"$ids")" -le 100 ] || exit 1
  # shellcheck disable=SC2046  # ids are numbers
  runs=$(jq -c '[input_filename, .]' $(printf "$STUB_API/_repos_o_r_check-suites_%s_check-runs\n" $ids)) || exit 1
  noted=$(jq -r --argjson n "$jobs" '.[1].check_runs[:$n][] | select(.output.annotations_count > 0) | .id' <<<"$runs")
  # shellcheck disable=SC2046
  anns=$([ -z "$noted" ] || jq -c '[input_filename, .]' $(printf "$STUB_API/_repos_o_r_check-runs_%s_annotations\n" $noted)) || exit 1
  jq -c -n --argjson j "$jobs" --argjson n "$notes" --slurpfile r <(printf '%s' "$runs") --slurpfile a <(printf '%s' "$anns") '
    ($a | map({key: (.[0] | capture("check-runs_(?<i>[0-9]+)_").i), value: .[1]}) | from_entries) as $by
    | {data: {nodes: [$r[] | (.[0] | capture("check-suites_(?<i>[0-9]+)_").i | tonumber) as $id | .[1].check_runs | {databaseId: $id, checkRuns: {pageInfo: {hasNextPage: (length > $j)},
        nodes: [.[:$j][] | ($by[.id | tostring] // []) | {annotations: {pageInfo: {hasNextPage: (length > $n)}, nodes: .[:$n]}}]}}]}}'
  exit
fi
printf '%s\n' "$path" >> "$STUB_API/.calls" 2>/dev/null || true
printf '%s %s\n' "$path" "${GH_TOKEN:-}" >> "$STUB_API/.tokens" 2>/dev/null || true
key=$(printf '%s' "${path%%\?*}" | tr '/' '_')
f="$STUB_API/$key"
# A path with numbered answers (file.1, file.2, ...) answers them in order and
# then repeats the last: GitHub's mergeable state changes between two reads.
if [ -f "$f.1" ]; then
  n=$(( $(cat "$f.n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$f.n"
  while [ ! -f "$f.$n" ]; do n=$((n - 1)); done
  f="$f.$n"
fi
[ -f "$f" ] || exit 1
# A list of runs by date, as GitHub serves it: the runs of those days, their whole
# count, and one page of at most 100, with nothing past the first 1,000.
if [[ "$path" =~ /runs\?created=([0-9-]+)\.\.([0-9-]+)\&.*\&page=([0-9]+)$ ]]; then
  jq -c --arg a "${BASH_REMATCH[1]}" --arg b "${BASH_REMATCH[2]}" --argjson p "${BASH_REMATCH[3]}" \
    '[.workflow_runs[] | select((.created_at // $a)[:10] | . >= $a and . <= $b)]
     | {total_count: length, workflow_runs: .[:1000][($p - 1) * 100:$p * 100]}' "$f"
  exit
fi
# A `labels=` query keeps the items carrying that label, as GitHub does.
label=$(printf '%s' "$path" | grep -oE '[?&]labels=[^&]*' | sed 's/^.labels=//' || true)
if [ -n "$label" ]; then
  jq --arg l "$label" 'if type == "array" then map(select([(.labels // [])[].name] | index($l))) else . end' "$f" | jq -r "$jqx"
else
  jq -r "$jqx" "$f"
fi
EOF
chmod +x "$WORK/bin/gh"
# `sleep` only records, so a test can count the waits.
printf '#!/usr/bin/env bash\necho "$*" >> "${WORK_SLEEPS:-/dev/null}"\n' > "$WORK/bin/sleep"
chmod +x "$WORK/bin/sleep"

# scenario TIER-FIELDS CHECKS VERDICT [DRAFT] [LABELS] [ROUNDS]; MSTATE sets mergeable_state,
# TYPE the issue type (Chore by default, empty for none), JUDGE the App's judge verdict
api() { mkdir -p "$WORK/api"; printf '%s' "$2" > "$WORK/api/$(printf '%s' "$1" | tr '/' '_')"; }
scenario() {
  rm -rf "$WORK/api"
  local mode="$1" checks="$2" verdict="$3" draft="${4:-false}" labels="${5:-[\"agent:iterate\"]}" rounds="${6:-0}"
  api /repos/o/r/pulls/5 "{\"state\":\"open\",\"title\":\"feat: x\",\"draft\":$draft,\"labels\":$(jq -c '[.[]|{name:.}]' <<<"$labels"),
    \"head\":{\"sha\":\"abc\",\"ref\":\"feat/1-x\",\"repo\":{\"full_name\":\"o/r\"}},
    \"base\":{\"ref\":\"main\",\"repo\":{\"full_name\":\"o/r\"}},\"body\":\"text\n\nCloses #1\",
    \"mergeable_state\":\"${MSTATE:-clean}\",\"created_at\":\"2026-11-02T00:00:00Z\",\"user\":{\"login\":\"${AUTHOR:-dodi-smart-github-assistant[bot]}\"}}"
  api /repos/o/r/issues/1/labels '[]'
  local m r e; read -r m r e <<<"$mode"
  local itype='null'; [ -z "${TYPE-Chore}" ] || itype="{\"name\":\"${TYPE-Chore}\"}"
  api graphql-issue "{\"data\":{\"repository\":{\"issue\":{\"issueType\":$itype,\"createdAt\":\"2026-11-01T09:00:00Z\",\"title\":\"CSV export\",\"issueFieldValues\":{\"nodes\":[
    {\"name\":\"$m\",\"field\":{\"name\":\"Agent mode\"}},{\"name\":\"$r\",\"field\":{\"name\":\"Risk\"}},
    {\"name\":\"$e\",\"field\":{\"name\":\"Effort\"}},{\"name\":\"Plan ready\",\"field\":{\"name\":\"Triage state\"}},
    {\"name\":\"Medium\",\"field\":{\"name\":\"Priority\"}},{\"name\":\"P2\",\"field\":{\"name\":\"Severity\"}}]}}}}}"
  local msgs='[{"commit":{"message":"feat: x\n\nFactory-Round: 0"}}'
  for ((i = 1; i <= rounds; i++)); do msgs="$msgs,{\"commit\":{\"message\":\"fix: y\n\nFactory-Round: $i\"}}"; done
  api /repos/o/r/pulls/5/commits "$msgs]"
  if [ -n "$checks" ]; then
    api /repos/o/r/commits/abc/check-runs "{\"check_runs\":[{\"name\":\"checks / PR Checks\",\"status\":\"${checks%% *}\",\"conclusion\":\"${checks#* }\",\"started_at\":\"1\",\"details_url\":\"https://x/o/r/actions/runs/77/job/1\"}]}"
  else
    api /repos/o/r/commits/abc/check-runs '{"check_runs":[]}'
  fi
  local sts='[]'
  [ -z "$verdict" ] || sts=$(jq -c --arg s "$verdict" '. + [{context: "review / verdict", state: $s, creator: {login: "app[bot]"}, id: 1}]' <<<"$sts")
  [ -z "${JUDGE:-}" ] || sts=$(jq -c --arg s "$JUDGE" '. + [{context: "judge / verdict", state: $s, creator: {login: "app[bot]"}, id: 2}]' <<<"$sts")
  api /repos/o/r/commits/abc/statuses "$sts"
}
decide() {  # decide [EVENT_SHA] -> action
  : > "$WORK/out"
  env -i PATH="$WORK/bin:$PATH" HOME="$WORK" STUB_API="$WORK/api" REPO=o/r PR=5 EVENT_SHA="${1:-}" \
    APP_BOT="${APP_BOT-app[bot]}" MAX_ROUNDS=3 MAX_COST_USD="${COST:-}" MERGEABLE_WAIT=0 GITHUB_OUTPUT="$WORK/out" \
    bash "$F" decide > "$WORK/log" 2>&1
  val action
}

AUTHOR='renovate[bot]' scenario 'Autonomous Low Low' 'completed failure' ''
expect "a Renovate PR with agent:iterate stops" test "$(decide)" = stop
expect "and says deps-verify owns it"         grep -q 'dependency-bot PR' "$WORK/out"
AUTHOR='dependabot[bot]' scenario 'Autonomous Low Low' 'completed success' 'success'
expect "a green, approved Dependabot PR is not landed" test "$(decide)" = stop
scenario 'Autonomous Low Low' 'completed failure' ''
expect "red checks start a fix round"         test "$(decide)" = fix-ci
expect "and the failed run is named"          test "$(val run-id)" = 77
expect "and the fields the model policy reads are out" bash -c 'grep -qx "risk=Low" "$1" && grep -qx "effort=Low" "$1" && grep -qx "priority=Medium" "$1" && grep -qx "severity=P2" "$1"' _ "$WORK/out"
expect "a run with no jobs to read is not lint-only" test -z "$(val signals)"
jobs() { api /repos/o/r/actions/runs/77/jobs "{\"jobs\":$1}"; }
hk='{"name":"hk check --all","conclusion":"failure"}'
agg='{"name":"checks / PR Checks","conclusion":"failure","steps":[{"name":"Fail when a job failed","conclusion":"failure"}]}'
jobs "[{\"name\":\"checks / checks\",\"conclusion\":\"failure\",\"steps\":[$hk]},$agg]"
decide >/dev/null
expect "only hk failed, beside the aggregate job: lint-only" test "$(val signals)" = lint-only
jobs "[{\"name\":\"checks / checks\",\"conclusion\":\"failure\",\"steps\":[$hk]},{\"name\":\"checks / test\",\"conclusion\":\"failure\",\"steps\":[{\"name\":\"Run phases\",\"conclusion\":\"failure\"}]},$agg]"
decide >/dev/null
expect "hk and tests failed: not lint-only"   test -z "$(val signals)"
jobs "[{\"name\":\"checks / build\",\"conclusion\":\"failure\",\"steps\":[]},$agg]"
decide >/dev/null
expect "a job that failed with no failed step: not lint-only" test -z "$(val signals)"
scenario 'Autonomous Low Low' 'completed failure' '' false '["agent:iterate"]' 1
jobs "[{\"name\":\"checks / checks\",\"conclusion\":\"failure\",\"steps\":[$hk]},$agg]"
decide >/dev/null
expect "after a fix round lint is not checked: the next round is Opus anyway" test -z "$(val signals)"
scenario 'Autonomous Low Low' 'completed failure' '' false '["agent:iterate"]' 3
expect "red after 3 rounds gives up"          test "$(decide)" = give-up
# The cost cap. Spend is the `Agent run` notices on the agent workflows' runs that
# can hold the issue's (issue=1) and its PR's (pr=5). Unpriced runs add nothing.
run() {  # run SUITE WORKFLOW CONCLUSION EVENT BRANCH TITLE CREATED
  jq -nc --argjson s "$1" --arg w "$2" --arg c "$3" --arg e "$4" --arg b "$5" --arg t "$6" --arg at "$7" \
    '{check_suite_id: $s, check_suite_node_id: "CS_\($s)", conclusion: $c, event: $e, head_branch: $b, display_title: $t, created_at: $at,
      referenced_workflows: [{path: "dodi-smart/.github/.github/workflows/\($w).yml@refs/tags/v1"}]}'
}
runs() { api "/repos/o/r/actions/workflows/$1/runs" "{\"workflow_runs\":[$2]}"; }
note() { jq -nc --arg m "$1" --arg t "${2:-Agent run}" '{title: $t, message: $m}'; }
spend() {  # the workflows, runs, jobs and notices behind 20.5 USD for issue #1, one run of it unpriced
  api /repos/o/r/actions/workflows '{"workflows":[{"id":11},{"id":12},{"id":13}]}'
  # PR Iterate: a fix round since the PR opened counts; one from before it is never opened.
  runs 11 "$(run 101 pr-iterate success workflow_run main 'PR Iterate' 2026-11-05T00:00:00Z),
           $(run 108 pr-iterate success workflow_run main 'PR Iterate' 2026-11-01T10:00:00Z)"
  # Agents: the issue's implement runs, skipped or not, and another issue's, by title.
  runs 12 "$(run 104 issue-implement failure issues main 'CSV export' 2026-11-01T10:00:00Z),
           $(run 103 issue-implement skipped issues main 'CSV export' 2026-11-01T10:00:00Z),
           $(run 107 issue-implement success issues main 'Other issue' 2026-11-03T00:00:00Z)"
  # PR Checks calls no agent workflow, so its runs are never listed.
  runs 13 "$(run 102 pr-checks failure pull_request feat/1-x 'feat: x' 2026-11-05T00:00:00Z)"
  api /repos/o/r/check-suites/101/check-runs '{"check_runs":[{"id":1001,"output":{"annotations_count":2}},{"id":1002,"output":{"annotations_count":0}}]}'
  api /repos/o/r/check-runs/1001/annotations "[$(note 'stage=fix-ci model=m turns=9 cost=12.5 priced=table wall=60 pr=5 (fix: a=b)'),$(note 'x=1' Warning)]"
  api /repos/o/r/check-suites/104/check-runs '{"check_runs":[{"id":1004,"output":{"annotations_count":3}}]}'
  api /repos/o/r/check-runs/1004/annotations "[$(note 'stage=implement model=m turns=40 cost=8 priced=table wall=900 issue=1 (implement)'),
    $(note 'stage=implement model=m turns=? cost=? priced=none wall=? issue=1 (implement)'),
    $(note 'stage=implement model=m turns=3 cost=100 priced=table wall=9 issue=2 (implement)'),
    $(note 'stage=review model=m turns=3 cost=50 priced=table wall=9 pr=6 (review)')]"
  local s; for s in 102 103 107 108; do
    api /repos/o/r/check-suites/$s/check-runs "{\"check_runs\":[{\"id\":$s$s,\"output\":{\"annotations_count\":1}}]}"
    api /repos/o/r/check-runs/$s$s/annotations "[$(note 'stage=x model=m turns=1 cost=999 priced=table wall=1 issue=1 pr=5 (x)')]"
  done
}
scenario 'Autonomous Low Low' 'completed failure' '' false '["agent:iterate"]' 1; spend
expect "at the cost cap red checks give up, though rounds are left" test "$(COST=20 decide)" = give-up
expect "and the breaker is the cost one"      test "$(val breaker)" = cost
expect "only the agent workflows' runs that can hold the issue's spend are opened" \
  test "$(grep -oE 'graphql-suites .*[0-9]|check-suites/[0-9]+|workflows/[0-9]+/runs\?created' "$WORK/api/.calls" | sort -u | paste -sd ' ' -)" \
       = 'graphql-suites 101 104 workflows/11/runs?created workflows/12/runs?created'
expect "the reason gives the spend, the cap and the unpriced run" \
  test "$(val reason)" = 'PR Checks is red, and issue #1 has spent 20.5 USD of its 20 USD cap over 3 agent runs; 1 unpriced run is not in that sum'
expect "under the cap the fix round runs"     test "$(COST=25 decide)" = fix-ci
expect "and its reason still names the unpriced run" \
  test "$(val reason)" = 'PR Checks failed on abc; issue #1 has spent 20.5 USD of 25; 1 unpriced run is not in that sum'
expect "with no cap set no spend is read"     test "$(rm -f "$WORK/api/.calls"; decide) $(grep -cE 'graphql-suites|check-suites' "$WORK/api/.calls")" = 'fix-ci 0'
expect "a cap that is not a number caps nothing" test "$(COST=lots decide)" = fix-ci
expect "and says so"                          grep -q 'max-cost-usd "lots" is not a number' "$WORK/out"
rm "$WORK/api/_repos_o_r_check-runs_1004_annotations"
expect "unreadable spend gives up: the breaker fails closed" test "$(COST=1 decide) $(val breaker)" = 'give-up cost'
expect "and the reason says why" \
  test "$(val reason)" = 'PR Checks is red, and the agent spend of issue #1 could not be read, so the cost cap cannot be checked'
scenario 'Autonomous Low Low' 'completed failure' '' false '["agent:iterate"]' 1; spend
# Assist on a comment on the PR: issue_comment, the default branch, the PR's title.
api /repos/o/r/actions/workflows '{"workflows":[{"id":11},{"id":12},{"id":13},{"id":14}]}'
runs 14 "{\"conclusion\":\"startup_failure\",\"referenced_workflows\":[]}, $(run 109 claude-assist success issue_comment main 'feat: x' 2026-11-06T00:00:00Z)"
api /repos/o/r/check-suites/109/check-runs '{"check_runs":[{"id":1009,"output":{"annotations_count":1}}]}'
api /repos/o/r/check-runs/1009/annotations "[$(note 'stage=assist model=m turns=2 cost=1 priced=table wall=9 pr=5 (assist)')]"
expect "a comment run on the PR counts, found past a run that failed to start" \
  test "$(COST=21 decide): $(val reason)" = 'give-up: PR Checks is red, and issue #1 has spent 21.5 USD of its 21 USD cap over 4 agent runs; 1 unpriced run is not in that sum'
scenario 'Autonomous Low Low' 'completed success' 'failure' false '["agent:iterate"]' 1; spend
expect "a changes verdict at the cost cap gives up" test "$(COST=20 decide)" = give-up
MSTATE=dirty scenario 'Autonomous Low Low' '' '' false '["agent:iterate"]' 1; spend
expect "a conflict at the cost cap gives up"  test "$(COST=20 decide)" = give-up
scenario 'Autonomous Low Low' 'completed success' 'success'; spend
expect "a green, approved PR over the cap still lands: no round is started" test "$(COST=1 decide)" = land
scenario 'Autonomous Low Low' 'completed failure' '' false '["agent:iterate"]' 1; spend
api /repos/o/r/pulls/5 "$(jq -c '.body = "no issue"' "$WORK/api/_repos_o_r_pulls_5")"
expect "with no issue only the PR's own spend counts" test "$(COST=13 decide) $(COST=12.5 decide): $(val reason)" = 'fix-ci give-up: PR Checks is red, and #5 has spent 12.5 USD of its 12.5 USD cap over 1 agent run'

scenario 'Autonomous Low Low' 'in_progress none' ''
expect "running checks wait"                  test "$(decide)" = stop
scenario 'Autonomous Low Low' '' ''
expect "no checks yet waits"                  test "$(decide)" = stop
scenario 'Autonomous Low Low' 'completed success' '' true
expect "a green draft at merge is marked ready" test "$(decide)" = ready
scenario 'Autonomous Low Low' '' '' true
expect "a draft PR Checks skipped is marked ready too" test "$(decide)" = ready
scenario 'Autonomous Low Low' 'completed failure' '' true
expect "a red draft is fixed before it is marked ready" test "$(decide)" = fix-ci
scenario 'Supervised Low Low' '' '' true
expect "a draft-tier draft is never marked ready" test "$(decide)" = stop
scenario 'Autonomous Medium Low' 'completed success' '' true
expect "a green draft at ready is marked ready" test "$(decide)" = ready
scenario 'Supervised Low Low' 'completed success' '' true
expect "a green draft at draft tier stays a draft" test "$(decide)" = stop
scenario 'Autonomous Low Low' 'completed success' '' false '["agent:iterate"]' 1
expect "a fix round with no verdict asks for review" test "$(decide)" = review
scenario 'Autonomous Low Low' 'completed success' '' false '["agent:iterate","agent:review"]' 1
expect "but only once"                        test "$(decide)" = stop
scenario 'Autonomous Low Low' 'completed success' ''
expect "round 0 with no verdict asks for review too: ready_for_review reviews no App PR" test "$(decide)" = review
scenario 'Autonomous Low Low' 'completed success' 'failure'
expect "a changes verdict starts a fix round" test "$(decide)" = fix-review
scenario 'Autonomous Low Low' 'completed success' 'failure' false '["agent:iterate"]' 3
expect "changes after 3 rounds gives up"      test "$(decide)" = give-up
scenario 'Autonomous Low Low' 'completed success' 'success'
expect "green and approved at merge lands"    test "$(decide)" = land
# Only a Chore lands on the review alone; anything else asks the judge.
TYPE=Bug scenario 'Autonomous Low Low' 'completed success' 'success'
expect "an approved Bug at merge asks the judge" test "$(decide)" = judge
expect "and outputs the issue type"           test "$(val type)" = Bug
TYPE='' scenario 'Autonomous Low Low' 'completed success' 'success'
expect "an untyped issue asks the judge too"  test "$(decide)" = judge
TYPE=Improvement scenario 'Autonomous Low Low' 'completed success' 'success' false '["agent:iterate","agent:judge"]'
expect "a judge already asked is not asked again" test "$(decide)" = stop
TYPE=Bug JUDGE=pending scenario 'Autonomous Low Low' 'completed success' 'success'
expect "a pending judge waits"                test "$(decide)" = stop
TYPE=Bug JUDGE=success scenario 'Autonomous Low Low' 'completed success' 'success'
expect "a Bug the judge approves lands"       test "$(decide)" = land
TYPE=Bug JUDGE=failure scenario 'Autonomous Low Low' 'completed success' 'success'
expect "the judge's changes start a fix round" test "$(decide)" = fix-review
TYPE=Bug JUDGE=failure scenario 'Autonomous Low Low' 'completed success' 'success' false '["agent:iterate"]' 3
expect "the judge's changes after 3 rounds give up" test "$(decide)" = give-up
TYPE=Bug JUDGE=failure scenario 'Autonomous Low Low' 'completed success' 'success' false '["agent:iterate"]' 1; spend
expect "the judge's changes at the cost cap give up" test "$(COST=20 decide) $(val breaker)" = 'give-up cost'
TYPE=Bug JUDGE=error scenario 'Autonomous Low Low' 'completed success' 'success'
expect "a judge that timed out hands off"     test "$(decide)" = handoff
TYPE=Bug scenario 'Autonomous Medium Medium' 'completed success' 'success'
expect "a Bug below tier merge still hands off without the judge" test "$(decide)" = handoff
JUDGE=failure scenario 'Autonomous Low Low' 'completed success' 'success'
expect "a Chore ignores the judge"            test "$(decide)" = land
scenario 'Autonomous Medium Medium' 'completed success' 'success'
expect "green and approved at ready is done"  test "$(decide)" = handoff
scenario 'Supervised Low Low' 'completed success' 'success'
expect "green and approved at draft tier is done, never land" test "$(decide)" = handoff
# Only the org App's verdict counts, and of its verdicts the newest.
verdicts() { api /repos/o/r/commits/abc/statuses "$(jq -c '[.[] | {context: "review / verdict", state: .[0], creator: {login: .[1]}, id: .[2]}]' <<<"$1")"; }
scenario 'Autonomous Low Low' 'completed success' ''
verdicts '[["success","mallory",9]]'
expect "an approval from anyone but the App is no verdict: review is asked for" test "$(decide)" = review
scenario 'Autonomous Low Low' 'completed success' ''
verdicts '[["failure","mallory",9]]'
expect "and a forged changes verdict starts no fix round" test "$(decide)" = review
scenario 'Autonomous Low Low' 'completed success' ''
verdicts '[["pending","mallory",9],["failure","app[bot]",2]]'
expect "a newer forged status does not hide the App's verdict" test "$(decide)" = fix-review
scenario 'Autonomous Low Low' 'completed success' ''
verdicts '[["failure","app[bot]",2],["success","app[bot]",5]]'
expect "the App's newest verdict wins, whatever the list order" test "$(decide)" = land
scenario 'Autonomous Low Low' 'completed success' 'success'
expect "with no App login no verdict counts, so nothing lands" test "$(APP_BOT='' decide)" = review
scenario 'Autonomous Low Low' 'completed success' 'success' false '["agent:iterate","agent:no-touch"]'
expect "agent:no-touch on the PR stops everything" test "$(decide)" = stop
scenario 'Autonomous Low Low' 'completed success' 'success'
api /repos/o/r/issues/1/labels '[{"name":"agent:no-touch"}]'
expect "agent:no-touch on the issue stops everything" test "$(decide)" = stop
scenario 'Autonomous Low Low' 'completed success' 'success' false '[]'
expect "no agent:iterate, no loop"            test "$(decide)" = stop
scenario 'Autonomous Low Low' 'completed success' 'success'
expect "an event for an older commit stops"   test "$(decide old)" = stop
scenario 'Autonomous Low Low' 'completed success' 'success'
rm "$WORK/api/graphql-issue"
expect "unreadable fields are draft, never land" test "$(decide)" = handoff

# A read that fails is not a clean answer: the loop waits for the next event.
scenario 'Autonomous Low Low' 'completed success' 'success'; rm "$WORK/api/_repos_o_r_issues_1_labels"
expect "an issue whose labels cannot be read stops" test "$(decide): $(val reason)" = 'stop: could not read the labels of issue #1'
scenario 'Autonomous Low Low' 'completed failure' '' false '["agent:iterate"]' 3; rm "$WORK/api/_repos_o_r_pulls_5_commits"
expect "unread commits are not zero rounds"   test "$(decide): $(val reason)" = 'stop: could not read the commits of #5'
scenario 'Autonomous Low Low' 'completed failure' '' true; rm "$WORK/api/_repos_o_r_commits_abc_check-runs"
expect "a draft whose checks cannot be read is not marked ready" test "$(decide): $(val reason)" = 'stop: could not read PR Checks on abc'
scenario 'Autonomous Low Low' 'completed success' 'failure'; rm "$WORK/api/_repos_o_r_commits_abc_statuses"
expect "unread statuses are not a missing review" test "$(decide): $(val reason)" = 'stop: could not read the statuses of abc'
# A conflicted PR is judged before its checks. Only `dirty` is a conflict;
# everything else merges and is left alone.
MSTATE=dirty scenario 'Autonomous Low Low' '' ''
expect "a conflicted PR is updated, though no checks ran" test "$(decide)" = update
expect "and the state is out"                 test "$(val mergeable-state)" = dirty
# Checks, draft and tier change nothing: the conflict is judged before them.
for c in 'red checks|Autonomous Low Low|completed failure|false' 'a draft|Autonomous Low Low||true' 'a supervised tier|Supervised Low Low||false'; do
  IFS='|' read -r name tier checks draft <<<"$c"
  MSTATE=dirty scenario "$tier" "$checks" '' "$draft"
  expect "a conflicted PR is updated first: $name" test "$(decide)" = update
done
MSTATE=dirty scenario 'Autonomous Low Low' '' '' false '["agent:iterate"]' 2
expect "a merge round counts: two rounds of three still update" test "$(decide)" = update
MSTATE=dirty scenario 'Autonomous Low Low' '' '' false '["agent:iterate"]' 3
expect "a conflict at the round cap gives up" test "$(decide)" = give-up
expect "and says why"                         grep -q 'conflicts with its base after 3 fix rounds' "$WORK/out"
MSTATE=dirty scenario 'Autonomous Low Low' '' '' false '["agent:iterate","agent:no-touch"]'
expect "agent:no-touch on a conflicted PR still stops" test "$(decide)" = stop
MSTATE=dirty scenario 'Autonomous Low Low' '' '' false '[]'
expect "a conflicted PR without agent:iterate is not touched" test "$(decide)" = stop
MSTATE=dirty scenario 'Autonomous Low Low' '' ''
api /repos/o/r/issues/1/labels '[{"name":"agent:no-touch"}]'
expect "agent:no-touch on the issue of a conflicted PR still stops" test "$(decide)" = stop
MSTATE=dirty AUTHOR='renovate[bot]' scenario 'Autonomous Low Low' '' ''
expect "a conflicted dependency-bot PR is not the loop's" test "$(decide)" = stop
MSTATE=dirty scenario 'Autonomous Low Low' '' ''
expect "an event for an older commit on a conflicted PR stops" test "$(decide old)" = stop
for st in clean behind unstable blocked; do
  MSTATE=$st scenario 'Autonomous Low Low' 'completed failure' ''
  expect "mergeable_state $st is no conflict: red checks still start a fix" test "$(decide)" = fix-ci
done
# A draft reads `draft` whether or not it conflicts; `mergeable` says which.
MSTATE=draft scenario 'Autonomous Low Low' '' '' true
jq '.mergeable = false' "$WORK/api/_repos_o_r_pulls_5" > "$WORK/api/x" && mv "$WORK/api/x" "$WORK/api/_repos_o_r_pulls_5"
expect "a draft GitHub cannot merge is a conflict, and is updated" test "$(decide)" = update
MSTATE=draft scenario 'Supervised Low Low' 'completed failure' '' true
jq '.mergeable = true' "$WORK/api/_repos_o_r_pulls_5" > "$WORK/api/x" && mv "$WORK/api/x" "$WORK/api/_repos_o_r_pulls_5"
expect "a draft that merges is no conflict"   test "$(decide)" = fix-ci
# GitHub answers `unknown` until it has computed the state: one re-read.
pr_seq() {  # pr_seq N STATE: the Nth answer to a read of the PR
  jq --arg s "$2" '.mergeable_state = $s' "$WORK/api/_repos_o_r_pulls_5" > "$WORK/api/_repos_o_r_pulls_5.$1"
}
MSTATE=unknown scenario 'Autonomous Low Low' 'completed failure' ''
pr_seq 1 unknown; pr_seq 2 dirty
expect "unknown, then dirty on the re-read, is updated" test "$(decide)" = update
MSTATE=unknown scenario 'Autonomous Low Low' 'completed failure' ''
pr_seq 1 unknown; pr_seq 2 unknown
expect "unknown twice is no conflict: the normal rules decide" test "$(decide)" = fix-ci
expect "and the state stays unknown"          test "$(val mergeable-state)" = unknown
MSTATE=unknown scenario 'Autonomous Low Low' 'completed failure' ''
pr_seq 1 unknown; pr_seq 2 clean
expect "unknown, then clean, is no conflict"  test "$(decide)" = fix-ci
MSTATE=dirty scenario 'Autonomous Low Low' 'completed success' 'success'
pr_seq 1 dirty; pr_seq 2 clean
expect "a settled state is read once: dirty is not re-read into clean" test "$(decide)" = update
scenario 'Autonomous Low Low' 'completed success' 'success'
jq 'del(.mergeable_state)' "$WORK/api/_repos_o_r_pulls_5" > "$WORK/api/x" && mv "$WORK/api/x" "$WORK/api/_repos_o_r_pulls_5"
expect "a PR with no mergeable_state at all is no conflict: green and approved lands" test "$(decide)" = land

# 5. fields: a failed read says so, so implement fails instead of refusing.
fields() {
  : > "$WORK/out"
  env -i PATH="$WORK/bin:$PATH" HOME="$WORK" STUB_API="$WORK/api" REPO=o/r ISSUE=1 \
    GITHUB_OUTPUT="$WORK/out" bash "$F" fields > "$WORK/log" 2>&1
}
scenario 'Autonomous Low Low' '' ''
fields
expect "fields reads the state and the tier" bash -c 'grep -qx "state=Plan ready" "$1" && grep -qx "tier=merge" "$1" && grep -qx "read=true" "$1"' _ "$WORK/out"
expect "and the priority" grep -qx "priority=Medium" "$WORK/out"
rm "$WORK/api/graphql-issue"
fields
expect "an unreadable issue says read=false and tier draft" bash -c 'grep -qx "read=false" "$1" && grep -qx "tier=draft" "$1"' _ "$WORK/out"

# 6. sweep: the open agent PRs that conflict. It lists; it edits nothing.
sweep_pr() {  # sweep_pr NUM STATE [LABEL...]: an open PR as the issues list and the PR read show it
  local n="$1" st="$2" l; shift 2
  l=$(printf '%s\n' "$@" | jq -R . | jq -sc 'map({name: .})')
  jq -c --argjson n "$n" --argjson l "$l" '. + [{number: $n, pull_request: {}, labels: $l}]' "$WORK/api/_repos_o_r_issues" > "$WORK/api/x" \
    && mv "$WORK/api/x" "$WORK/api/_repos_o_r_issues"
  api "/repos/o/r/pulls/$n" "{\"state\":\"open\",\"labels\":$l,\"mergeable_state\":\"$st\",\"head\":{\"repo\":{\"full_name\":\"${FORK:-o/r}\"}},\"base\":{\"repo\":{\"full_name\":\"o/r\"}},\"user\":{\"login\":\"${AUTHOR:-claude[bot]}\"}}"
}
sweep() {
  : > "$WORK/out"; : > "$WORK/sleeps"; rm -f "$WORK"/api/*.n
  env -i PATH="$WORK/bin:$PATH" HOME="$WORK" STUB_API="$WORK/api" WORK_SLEEPS="$WORK/sleeps" REPO=o/r MERGEABLE_WAIT=0 MAX_DEPENDENCY_UPDATES="${MAX_DEPENDENCY_UPDATES:-}" \
    GITHUB_OUTPUT="$WORK/out" bash "$F" sweep > "$WORK/log" 2>&1
  val dirty
}
rm -rf "$WORK/api"; mkdir -p "$WORK/api"; echo '[]' > "$WORK/api/_repos_o_r_issues"
expect "no agent PRs: nothing dirty"          test -z "$(sweep)"
sweep_pr 11 dirty agent:iterate
sweep_pr 12 clean agent:iterate
sweep_pr 13 behind agent:iterate
sweep_pr 14 dirty agent:iterate agent:no-touch
FORK=someone/r sweep_pr 15 dirty agent:iterate
AUTHOR='renovate[bot]' sweep_pr 16 dirty agent:iterate
sweep_pr 17 dirty agent:iterate
jq -c '. + [{number: 19, labels: [{name: "agent:iterate"}]}]' "$WORK/api/_repos_o_r_issues" > "$WORK/api/x" \
  && mv "$WORK/api/x" "$WORK/api/_repos_o_r_issues"
api /repos/o/r/pulls/19 '{"state":"open","mergeable_state":"dirty","head":{"repo":{"full_name":"o/r"}},"base":{"repo":{"full_name":"o/r"}},"user":{"login":"claude[bot]"}}'
expect "sweep lists the open, same-repo, conflicted agent PRs: not no-touch, a fork, a dependency bot or a plain issue" \
  test "$(sweep)" = '11 17'
# Two PRs GitHub had not judged: the first read starts it, one wait, then both are read again.
sweep_pr 18 unknown agent:iterate
sweep_pr 20 unknown agent:iterate
for n in 18 20; do jq '.mergeable_state = "unknown"' "$WORK/api/_repos_o_r_pulls_$n" > "$WORK/api/_repos_o_r_pulls_$n.1"; done
jq '.mergeable_state = "dirty"' "$WORK/api/_repos_o_r_pulls_18" > "$WORK/api/_repos_o_r_pulls_18.2"
jq '.mergeable_state = "clean"' "$WORK/api/_repos_o_r_pulls_20" > "$WORK/api/_repos_o_r_pulls_20.2"
expect "a PR GitHub had not judged yet is read again" test "$(sweep)" = '11 17 18'
expect "and all of them are waited for once" test "$(wc -l < "$WORK/sleeps" | tr -d ' ')" = 1

# 6b. sweep's second list: dependency PRs deps-verify fixed that went stale.
# The deps:fixed list is read once; each candidate is read again for its state.
# The stub ignores the label query, so both sweep lists read the same file.
deps_pr() {  # deps_pr NUM STATE AUTHOR [LABEL...]
  local n="$1" st="$2" who="$3" l; shift 3
  l=$(printf '%s\n' "$@" | jq -R . | jq -sc 'map({name: .})')
  jq -c --argjson n "$n" --argjson l "$l" --arg who "$who" \
    '. + [{number: $n, pull_request: {}, labels: $l, user: {login: $who}}]' \
    "$WORK/api/_repos_o_r_issues" > "$WORK/api/x" && mv "$WORK/api/x" "$WORK/api/_repos_o_r_issues"
  api "/repos/o/r/pulls/$n" "{\"number\":$n,\"state\":\"open\",\"mergeable_state\":\"$st\",\"body\":\"${BODY:-}\",\"user\":{\"login\":\"$who\"},\"head\":{\"ref\":\"renovate/p$n\",\"sha\":\"s$n\",\"repo\":{\"full_name\":\"${FORK:-o/r}\"}},\"base\":{\"ref\":\"develop\",\"repo\":{\"full_name\":\"o/r\"}}}"
}
sweep > /dev/null
expect "no dependency PRs: an empty list, never nothing" test "$(val deps)" = '[]'
cp "$WORK/api/_repos_o_r_issues" "$WORK/issues.agent"
deps_pr 31 dirty 'renovate[bot]' deps:fixed deps:minor
deps_pr 32 behind 'renovate[bot]' deps:fixed
deps_pr 33 clean 'renovate[bot]' deps:fixed
deps_pr 34 dirty 'renovate[bot]' deps:verified
deps_pr 35 dirty 'renovate[bot]' deps:fixed deps:needs-manual
deps_pr 36 dirty 'renovate[bot]' deps:fixed agent:no-touch
deps_pr 37 dirty 'person' deps:fixed
FORK=someone/r deps_pr 38 dirty 'renovate[bot]' deps:fixed
BODY='- [x] <!-- rebase-check -->' deps_pr 39 dirty 'renovate[bot]' deps:fixed
deps_pr 40 unknown 'dependabot[bot]' deps:fixed
deps_pr 41 unknown 'renovate[bot]' deps:fixed
jq '.mergeable_state = "unknown"' "$WORK/api/_repos_o_r_pulls_40" > "$WORK/api/_repos_o_r_pulls_40.1"
jq '.mergeable_state = "behind"' "$WORK/api/_repos_o_r_pulls_40" > "$WORK/api/_repos_o_r_pulls_40.2"
jq '.mergeable_state = "unknown"' "$WORK/api/_repos_o_r_pulls_41" > "$WORK/api/_repos_o_r_pulls_41.1"
jq '.mergeable_state = "clean"' "$WORK/api/_repos_o_r_pulls_41" > "$WORK/api/_repos_o_r_pulls_41.2"

sweep > /dev/null
expect "sweep lists the fixed dependency PRs that are dirty or behind: not clean, unfixed, needs-manual, no-touch, a person's, a fork's, or one Renovate is rebuilding" \
  test "$(val deps | jq -c 'map(.number)')" = '[31,32,40]'
expect "each with what the update job checks out and merges" \
  test "$(val deps | jq -c '.[0]')" = '{"number":31,"head-ref":"renovate/p31","head-sha":"s31","base-ref":"develop"}'
expect "and the agent PR list is untouched by them" test "$(val dirty)" = '11 17 18'
expect "unknown dependency PRs share the agent PRs' one wait each sweep" test "$(wc -l < "$WORK/sleeps" | tr -d ' ')" = 2
: > "$WORK/out"; MAX_DEPENDENCY_UPDATES=0 sweep > /dev/null
expect "max-dependency-updates 0 lists nothing" test "$(val deps)" = '[]'
cp "$WORK/issues.agent" "$WORK/api/_repos_o_r_issues"

# 6c. generated: what a dependency update may take from the base.
G="$WORK/gen"; rm -rf "$G"; git init -q "$G"
printf 'db/migrations/**/*_snapshot.json linguist-generated=true\n' > "$G/.gitattributes"
gen() { ( cd "$G" && printf '%s\n' "$@" | bash "$F" generated ) | paste -sd ' ' -; }
expect "generated: a .gen. file, a generated/ dir, an attribute; never a lockfile or source" \
  test "$(gen web/src/app-shell.gen.ts src/generated/api.ts db/migrations/pg/0001_snapshot.json types_generated.go \
               bun.lock package-lock.json src/a.ts src/generator.ts)" = 'web/src/app-shell.gen.ts src/generated/api.ts db/migrations/pg/0001_snapshot.json types_generated.go'

# 6d. merge: the base merged into a stale branch, in real repos. update-deps
# takes generated files from the base (TAKE_GENERATED=true); the update job
# refuses every conflict.
D="$WORK/dm"
dm_repo() {  # a base with app.gen.ts and src/a.ts, a renovate branch with a fix round on it
  rm -rf "$D" "$D.git"; git init -q --bare -b develop "$D.git"; git clone -q "$D.git" "$D" 2>/dev/null
  git -C "$D" config user.name 'github-actions[bot]'; git -C "$D" config user.email 'fix@example.com'
  mkdir -p "$D/src"; printf 'gen 1\n' > "$D/src/app.gen.ts"; printf 'a 1\n' > "$D/src/a.ts"; printf 'lock 1\n' > "$D/bun.lock"
  git -C "$D" add -A; git -C "$D" commit -q -m init; git -C "$D" push -q origin develop
  git -C "$D" checkout -q -b renovate/x
}
dm_commit() { printf '%s\n' "$2" > "$D/$1"; git -C "$D" add -A; git -C "$D" commit -q -m "c $1"; }
dm_base() {  # dm_base FILE CONTENT: the base moves
  git -C "$D" checkout -q develop; dm_commit "$1" "$2"; git -C "$D" push -q origin develop; git -C "$D" checkout -q renovate/x
}
# dm [ENV...]: update-deps' merge, or with ENV the command and flags to run.
dm() {
  : > "$WORK/out"
  ( cd "$D" && env -i PATH="$PATH" HOME="$WORK" GIT_CONFIG_GLOBAL=/dev/null BASE_REF=develop GITHUB_OUTPUT="$WORK/out" \
      "${@:-TAKE_GENERATED=true}" TRAILER_KEY="${DM_TRAILER-Deps-Verify-Update}" bash "$F" "${DM_CMD:-merge}" ) > "$WORK/log" 2>&1
}
# valm KEY: a multi-line output, as GitHub reads `KEY<<DELIM` ... `DELIM`.
valm() { awk -v k="$1" 'd == "" && index($0, k "<<") == 1 { d = substr($0, length(k) + 3); next }
                        d != "" && $0 == d { exit } d != "" { print }' "$WORK/out"; }
dm_repo; dm_commit src/a.ts 'a fixed'; head=$(git -C "$D" rev-parse HEAD); dm_base src/b.ts 'b'
dm
expect "deps-merge: a base that moved cleanly is merged" test "$(git -C "$D" rev-list --parents -n 1 HEAD | awk '{ print NF }')" = 3
expect "deps-merge: base-sha is the head before it"      test "$(val base-sha)" = "$head"
expect "deps-merge: nothing refused, nothing to regenerate" bash -c '[ -z "$1" ] && [ -z "$(git -C "$2" log -1 --format=%B | git interpret-trailers --parse)" ]' _ "$(val refused)" "$D"
dm_repo; dm_commit src/app.gen.ts 'gen branch'; dm_base src/app.gen.ts 'gen base'
dm
expect "deps-merge: a conflict only in a generated file is resolved" test "$(git -C "$D" rev-list --parents -n 1 HEAD | awk '{ print NF }')" = 3
expect "deps-merge: by taking the base's version"         test "$(git -C "$D" show HEAD:src/app.gen.ts)" = 'gen base'
expect "deps-merge: named on the merge commit for deps-verify to regenerate" \
  test "$(git -C "$D" log -1 --format=%B | git interpret-trailers --parse)" = 'Deps-Verify-Regenerate: src/app.gen.ts'
dm_repo; dm_commit src/app.gen.ts 'gen branch'; dm_commit src/a.ts 'a branch'; dm_base src/app.gen.ts 'gen base'; dm_base src/a.ts 'a base'
head=$(git -C "$D" rev-parse HEAD)
dm
expect "deps-merge: a source conflict beside it is refused" \
  test "$(valm refused)" = $'the branch conflicts with `develop` in files it does not resolve:\n\n- `src/a.ts`'
expect "deps-merge: and the merge is aborted, nothing committed" \
  bash -c '[ "$(git -C "$1" rev-parse HEAD)" = "$2" ] && [ -z "$(git -C "$1" status --porcelain)" ]' _ "$D" "$head"
dm_repo; dm_commit bun.lock 'lock branch'; dm_base bun.lock 'lock base'
dm
expect "deps-merge: a lockfile conflict is never taken from the base" \
  test "$(valm refused)" = $'the branch conflicts with `develop` in files it does not resolve:\n\n- `bun.lock`'
expect "deps-merge: a refused merge leaves the conflict record" \
  test "$(val record)" = '<!-- dodi-factory:refusal {"v":1,"kind":"conflict","round":1,"rules":{},"findings":0} -->'
expect "merge: refuse-paths is the lockfile list" test "$(val refuse-paths)" = "$(cat "$HERE/../setup-stack/lockfiles.re")"
# The rounds update-deps counts: the merges on the branch that carry its trailer.
dm_repo; dm_base src/b.ts 'b'; dm
git -C "$D" commit -q --amend -m "$(git -C "$D" log -1 --format=%s)" -m 'Deps-Verify-Update: 1'
git -C "$D" push -q origin HEAD:refs/heads/renovate/x; dm_base src/c.ts 'c'; dm
expect "merge: TRAILER_KEY counts the branch's earlier merges as rounds" test "$(val rounds)" = 1
# The names the update-deps job used, still served for a caller on that workflow.
dm_repo; dm_commit src/app.gen.ts 'gen branch'; dm_base src/app.gen.ts 'gen base'
DM_CMD=deps-merge DM_TRAILER='' dm FOO=1
expect "deps-merge: still takes generated files from the base" test "$(git -C "$D" show HEAD:src/app.gen.ts)" = 'gen base'
# The update job: no generated file is taken, every conflict is refused with
# the files listed, and the record carries the round it would have been.
dm_repo; dm_commit src/app.gen.ts 'gen branch'; dm_base src/app.gen.ts 'gen base'
head=$(git -C "$D" rev-parse HEAD)
DM_TRAILER='' dm ROUNDS=2
expect "merge: without take-generated a generated-file conflict is refused" \
  test "$(valm refused)" = $'the branch conflicts with `develop` in files it does not resolve:\n\n- `src/app.gen.ts`'
expect "merge: and aborted, nothing committed" \
  bash -c '[ "$(git -C "$1" rev-parse HEAD)" = "$2" ] && [ -z "$(git -C "$1" status --porcelain)" ]' _ "$D" "$head"
expect "merge: rounds passes ROUNDS through"   test "$(val rounds)" = 2
expect "merge: the conflict record names the round it would have been" \
  test "$(val record)" = '<!-- dodi-factory:refusal {"v":1,"kind":"conflict","round":3,"rules":{},"findings":0} -->'
dm_repo; dm_commit src/a.ts 'a fixed'; dm_base src/b.ts 'b'
DM_TRAILER='' dm ROUNDS=0
expect "merge: without take-generated a clean merge still merges" \
  bash -c '[ "$(git -C "$1" rev-list --parents -n 1 HEAD | awk "{ print NF }")" = 3 ] && [ -z "$2" ]' _ "$D" "$(val refused)"

# 6e. handoff: the one "Branch not updated" comment, against a stub gh.
H="$WORK/ho"; mkdir -p "$H/bin"
cat > "$H/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  'api -X') cat > "$H/patch" ;;
  'pr comment') while [ $# -gt 0 ]; do [ "$1" = --body ] && printf '%s' "$2" > "$H/comment"; shift; done ;;
  api\ /repos/o/r/pulls/5) printf '%s\n' "$PR_BODY" ;;
  *) echo "unexpected gh $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$H/bin/gh"
ho() { rm -f "$H/comment" "$H/patch"; env -i PATH="$H/bin:$PATH" H="$H" REPO=o/r PR=5 PR_BODY="${PR_BODY:-}" GITHUB_SERVER_URL=https://gh GITHUB_RUN_ID=9 "$@" > "$WORK/log" 2>&1; }
NEXT='A person brings it up to date; the loop has stopped (`agent:iterate` removed). [Run log](https://gh/o/r/actions/runs/9)'
ho APP_TOKEN=app RECORD='<!-- dodi-factory:refusal {} -->' bash "$F" handoff 'conflicts in:' '' '- `a<!--b`'
expect "handoff: a person is asked, with the run log and the record" \
  test "$(cat "$H/comment")" = $'**Branch not updated:** conflicts in:\n\n- `a&lt;!--b`\n\n'"$NEXT"$'\n\n<!-- dodi-factory:refusal {} -->'
ho RECORD='<!-- dodi-factory:refusal {} -->' bash "$F" handoff ''
expect "handoff: no App token posts no record, and no reason still says why" \
  test "$(cat "$H/comment")" = $'**Branch not updated:** the branch could not be brought up to date\n\n'"$NEXT"
PR_BODY=$'notes\n - [ ] <!-- rebase-check -->If you want to rebase' ho APP_TOKEN=app REBASE_BOX=true bash "$F" handoff 'refused <!-- x'
expect "handoff: rebase-box ticks Renovate's box"  grep -q '\[x\] <!-- rebase-check -->' "$H/patch"
expect "handoff: and says so, the reason escaped" \
  test "$(cat "$H/comment")" = $'**Branch not updated:** refused &lt;!-- x\n\n'"Renovate's rebase box is ticked: it rebuilds the branch from the base, which drops the fix round, and deps-verify verifies and fixes the new head again. [Run log](https://gh/o/r/actions/runs/9)"
PR_BODY='no box' ho bash "$F" deps-handoff 'why'
expect "deps-handoff: still the rebase-box hand-off, a person asked with no box" \
  bash -c '[ ! -e "$1/patch" ] && [ "$(cat "$1/comment")" = "$2" ]' _ "$H" $'**Branch not updated:** why\n\nIt has no rebase box to tick, so a person brings it up to date. [Run log](https://gh/o/r/actions/runs/9)'

# 7. The dispatcher. `pick` decides from facts alone; `next` reads them.
pickf() {  # pickf FACTS -> the decision's lines in $WORK/out
  : > "$WORK/out"; GITHUB_OUTPUT="$WORK/out" bash "$F" pick <<<"$1" > "$WORK/log" 2>&1
}
iss() {  # iss NUM PRIORITY [JQ-PATCH]: a Plan ready, Autonomous issue, then the patch
  jq -nc --argjson n "$1" --arg p "$2" '{number: $n, priority: (if $p == "" then null else $p end),
    created: "2026-01-01T00:00:00Z", labels: [], state: "Plan ready", mode: "Autonomous"} | '"${3:-.}"
}
facts() {  # facts CAP PRS-JSON ISSUE...: SPEND USD priced, UNPRICED runs with no price, through tally
  local cap="$1" prs="$2" spend; shift 2
  spend=$(jq -nc --argjson u "${SPEND:-0}" --argjson n "${UNPRICED:-0}" '{cost: $u}, (range($n) | {cost: null})' \
    | bash "$F" tally)
  printf '%s\n' "$@" | jq -sc --argjson cap "$cap" --argjson prs "$prs" --argjson b "${BUDGET-100}" --argjson s "$spend" \
    '{required: "Plan ready", cap: $cap, ceiling_h: 24, now: 1000000, prs: $prs, issues: ., budget: $b, spend: $s}'
}
pr() { jq -nc --argjson n "$1" --argjson c "$2" --argjson w "${3:-null}" '{number: $n, closes: $c, waiting_since: ($w | if . == null then null else todate end)}'; }
two_issues=("$(iss 1 Low)" "$(iss 2 High)")

pickf "$(facts 2 '[]' "${two_issues[@]}")"
expect "the dispatcher picks the highest Priority"                     test "$(val action) $(val issue)" = 'dispatch 2'
pickf "$(facts 2 '[]' "$(iss 1 Low)" "$(iss 2 Medium)" "$(iss 3 Urgent)" "$(iss 4 High)" "$(iss 5 '')")"
expect "Urgent before High before Medium before Low"                   test "$(val issue)" = 3
pickf "$(facts 2 '[]' "$(iss 1 Low)" "$(iss 5 '')")"
expect "an unset Priority comes after Low"                             test "$(val issue)" = 1
pickf "$(facts 2 '[]' "$(iss 7 High '.created = "2026-03-01T00:00:00Z"')" "$(iss 8 High '.created = "2026-02-01T00:00:00Z"')")"
expect "at one Priority the oldest issue goes first"                   test "$(val issue)" = 8
pickf "$(facts 2 '[]' "$(iss 9 High)" "$(iss 8 High)")"
expect "and at one age the lowest number"                              test "$(val issue)" = 8

pickf "$(facts 2 '[]' "$(iss 2 Urgent '.labels = ["agent:no-touch"]')" "$(iss 1 Low)")"
expect "agent:no-touch is skipped"                                     test "$(val issue)" = 1
pickf "$(facts 2 '[]' "$(iss 2 Urgent '.labels = ["agent:no-touch"]')")"
expect "and with nothing else, it holds"                               test "$(val action)" = hold
pickf "$(facts 2 '[]' "$(iss 2 Urgent '.state = "Needs info"')" "$(iss 3 Urgent '.mode = "Supervised"')" \
                       "$(iss 4 Urgent '.mode = "Human only"')" "$(iss 5 Urgent '.mode = null')" "$(iss 1 Low)")"
expect "only Plan ready and Autonomous issues are picked"              test "$(val issue)" = 1
pickf "$(facts 2 '[]' "$(iss 2 Urgent '.state = "Ready for agent"')" "$(iss 3 Urgent '.state = "Blocked"')" "$(iss 1 Low)")"
expect "an issue implement started or gave up on is a person's to retry" test "$(val issue)" = 1
pickf "$(facts 2 '[]' "$(iss 2 Urgent '.blocked = 1')" "$(iss 1 Low '.blocked = 0')")"
expect "an issue with an open blocker, in any repo, is skipped"         test "$(val issue)" = 1
pickf "$(facts 2 '[]' "$(iss 2 Urgent '.blocked = 2')" "$(iss 3 Low '.blocked = 1')")"
expect "and with only blocked ones left, it holds and names them" \
  test "$(val action): $(val reason)" = 'hold: #2, #3 are Plan ready but blocked by an open issue'
pickf "$(facts 2 "[$(pr 20 2)]" "${two_issues[@]}")"
expect "an issue an open agent PR closes is not picked again"          test "$(val issue)" = 1

pickf "$(facts 2 "[$(pr 20 5)]" "${two_issues[@]}")"
expect "under the WIP cap it dispatches"                               test "$(val action) $(val wip)" = 'dispatch 1'
pickf "$(facts 2 "[$(pr 20 5),$(pr 21 6)]" "${two_issues[@]}")"
expect "two open agent PRs reach the default cap of 2"                 test "$(val action) $(val wip)" = 'hold 2'
pickf "$(facts 2 "[$(pr 20 5)]" "$(iss 6 Low '.labels = ["agent:implement"]')" "${two_issues[@]}")"
expect "an issue being implemented counts toward the cap"              test "$(val action) $(val wip)" = 'hold 2'
pickf "$(facts 2 "[$(pr 20 6)]" "$(iss 6 Low '.labels = ["agent:implement"]')" "${two_issues[@]}")"
expect "but not twice once its PR is open"                             test "$(val action) $(val wip)" = 'dispatch 1'
pickf "$(facts 3 "[$(pr 20 5),$(pr 21 6)]" "${two_issues[@]}")"
expect "a higher cap lets the third through"                           test "$(val action)" = dispatch
pickf "$(facts 0 '[]' "${two_issues[@]}")"
expect "a cap of 0 dispatches nothing"                                 test "$(val action)" = hold

h=3600; now=1000000
pickf "$(facts 9 "[$(pr 20 5 $((now - 30 * h))),$(pr 21 6 $((now - 2 * h)))]" "${two_issues[@]}")"
expect "a median review wait under the ceiling dispatches (30h and 2h: 16h)" test "$(val action) $(val review-wait-h)" = 'dispatch 16'
pickf "$(facts 9 "[$(pr 20 5 $((now - 30 * h))),$(pr 21 6 $((now - 25 * h))),$(pr 22 7 $((now - 1 * h)))]" "${two_issues[@]}")"
expect "a median at or over the ceiling holds (30h, 25h, 1h: 25h)"     test "$(val action) $(val review-wait-h)" = 'hold 25'
pickf "$(facts 9 "[$(pr 20 5 $((now - 24 * h)))]" "${two_issues[@]}")"
expect "exactly the ceiling holds"                                     test "$(val action)" = hold
pickf "$(facts 9 "[$(pr 20 5 $((now - 99 * h))),$(pr 21 6),$(pr 22 7)]" "${two_issues[@]}")"
expect "only PRs still waiting count: a draft or a reviewed PR has no wait" test "$(val action) $(val review-wait-h)" = 'hold 99'
pickf "$(facts 9 "[$(pr 20 5),$(pr 21 6)]" "${two_issues[@]}")"
expect "no PR waiting is no review wait"                               test "$(val action) $(val review-wait-h)" = 'dispatch '
pickf "$(facts 2 "[$(pr 20 5 $((now - 99 * h))),$(pr 21 6 $((now - 99 * h)))]" "${two_issues[@]}")"
expect "the cap is judged before the wait"                             grep -q 'WIP cap' "$WORK/out"

pickf "$(SPEND=12.345 UNPRICED=1 facts 2 '[]' "${two_issues[@]}")"
expect "under the monthly budget it dispatches, and says what was spent" \
  test "$(val action) $(val spend)" = 'dispatch 12.35'
expect "naming the unpriced run"                                       grep -q 'spent 12.35 USD of the 100 USD budget this month; 1 unpriced run is not in that sum' "$WORK/out"
pickf "$(SPEND=100 facts 2 '[]' "${two_issues[@]}")"
expect "at the monthly budget it holds"                                test "$(val action): $(val reason)" = 'hold: the agent spend has reached 100 USD of the 100 USD budget this month'
pickf "$(SPEND=150 UNPRICED=2 facts 2 '[]' "${two_issues[@]}")"
expect "over it too, and the unpriced runs are named" \
  test "$(val reason)" = 'the agent spend has reached 150 USD of the 100 USD budget this month; 2 unpriced runs are not in that sum'
pickf "$(BUDGET=null facts 2 '[]' "${two_issues[@]}")"
expect "with no budget nothing is dispatched"                          test "$(val action): $(val reason)" = 'hold: FACTORY_BUDGET_USD is not set: with no monthly budget nothing is dispatched'
pickf "$(BUDGET=0 facts 2 '[]' "${two_issues[@]}")"
expect "a budget of 0 dispatches nothing"                              test "$(val action)" = hold
pickf "$(SPEND=500 facts 2 "[$(pr 20 5),$(pr 21 6)]" "${two_issues[@]}")"
expect "the WIP cap is judged before the budget"                       grep -q 'WIP cap' "$WORK/out"

# next reads the facts in two GraphQL reads: the App's PRs, then the issues with their label history.
rm -rf "$WORK/api"; mkdir -p "$WORK/api"
gp() {  # gp NUM AUTHOR DRAFT BODY [REVIEWS-JSON] [READY-AT]
  jq -nc --argjson n "$1" --arg a "$2" --argjson d "$3" --arg b "$4" --argjson r "${5:-[]}" --arg ready "${6:-}" \
    '{number: $n, isDraft: $d, createdAt: "2026-11-10T00:00:00Z", body: $b,
      author: {__typename: (if ($a | test("^app$")) then "Bot" else "User" end), login: $a},
      reviews: {nodes: $r}, timelineItems: {nodes: (if $ready == "" then [] else [{createdAt: $ready}] end)}}'
}
bot_review='[{"author":{"__typename":"Bot","login":"pr-review"}}]'
api graphql-prs "{\"data\":{\"repository\":{\"pullRequests\":{\"nodes\":[
  $(gp 20 app false 'x

Closes #5' "$bot_review" 2026-11-11T00:00:00Z), $(gp 21 app true 'Closes #6'), $(gp 22 app false 'sync'), $(gp 23 someone false 'Closes #7')]}}}}"
gi() {  # gi NUM PRIORITY CREATED [STATE]: an Autonomous issue, Plan ready unless STATE
  jq -nc --argjson n "$1" --arg p "$2" --arg c "$3" --arg s "${4:-Plan ready}" '{number: $n, createdAt: $c, labels: {nodes: []},
    issueFieldValues: {nodes: [
      {name: $s, field: {name: "Triage state"}}, {name: "Autonomous", field: {name: "Agent mode"}},
      {name: $p, field: {name: "Priority"}}, {}]}}'
}
api graphql-issues "{\"data\":{\"repository\":{\"issues\":{\"nodes\":[
  $(gi 5 Urgent 2026-01-01T00:00:00Z), $(gi 8 High 2026-01-01T00:00:00Z 'Ready for agent'), $(gi 9 High 2026-01-02T00:00:00Z),
  $(gi 10 Medium 2026-01-01T00:00:00Z)]}}}}"
# This month's spend: 10 USD and one unpriced run, on a run of a shared agent workflow.
month() {
  api /repos/o/r/actions/workflows '{"workflows":[{"id":21},{"id":22}]}'
  runs 21 "$(run 301 issue-implement success issues main 'Any issue' 2026-11-03T00:00:00Z)"
  runs 22 "$(run 302 pr-checks success pull_request feat/9-x 'feat: y' 2026-11-03T00:00:00Z)"
  api /repos/o/r/check-suites/301/check-runs '{"check_runs":[{"id":3001,"output":{"annotations_count":2}}]}'
  api /repos/o/r/check-runs/3001/annotations '[{"title":"Agent run","message":"stage=implement model=m turns=4 cost=10 priced=table wall=9 issue=3 (implement)"},
    {"title":"Agent run","message":"stage=triage model=m turns=? cost=? priced=none wall=? issue=4 (triage)"}]'
}
month
nextf() {
  : > "$WORK/out"
  env -i PATH="$WORK/bin:$PATH" HOME="$WORK" STUB_API="$WORK/api" REPO=o/r DISPATCH="${DISPATCH-true}" APP_BOT='app[bot]' \
    GH_TOKEN=repo-token ISSUES_TOKEN="${ISSUES_TOKEN-org-token}" \
    WIP_CAP="${CAP:-2}" WAIT_CEILING_H="${CEIL:-24}" BUDGET_USD="${BUDGET_USD-50}" \
    NOW="$(jq -n '"2026-11-12T12:00:00Z" | fromdateiso8601')" \
    GITHUB_OUTPUT="$WORK/out" bash "$F" next > "$WORK/log" 2>&1
}
CAP=3 CEIL=48 nextf
expect "next counts the App's PRs that close an issue, and skips the closed issue and one implement started" \
  test "$(val action) $(val issue) $(val wip)" = 'dispatch 9 2'
expect "and the wait runs from the last ready_for_review, past a bot's review" test "$(val review-wait-h)" = 36
expect "and the month's spend is read from the 1st, unpriced runs named" \
  test "$(val spend)" = 10 && grep -q '1 unpriced run is not in that sum' "$WORK/out"
expect "the runs listed are this month's"                              grep -q 'created=2026-11-01\.\.' "$WORK/api/.calls"
cp "$WORK/api/graphql-issues" "$WORK/issues.bak"
jq '.data.repository.issues.nodes |= map(if .number == 9 then . + {issueDependenciesSummary: {blockedBy: 1}} else . end)' \
  "$WORK/issues.bak" > "$WORK/api/graphql-issues"
CAP=3 CEIL=48 nextf
expect "next reads each issue's open blockers and skips a blocked one"  test "$(val action) $(val issue)" = 'dispatch 10'
expect "and reads the issues with the org-wide token, the PRs with the repo's" \
  bash -c 'grep -qx "graphql-issues org-token" "$1" && grep -qx "graphql-prs repo-token" "$1"' _ "$WORK/api/.tokens"
jq '.data.repository.issues.nodes = []' "$WORK/issues.bak" > "$WORK/api/graphql-issues"; rm -f "$WORK/api/.calls"
CAP=3 CEIL=48 nextf
expect "with nothing to dispatch the month's spend is not read"        test "$(val action) $(val spend) $(grep -c workflows "$WORK/api/.calls")" = 'hold  0'
mv "$WORK/issues.bak" "$WORK/api/graphql-issues"
CAP=3 CEIL=48 BUDGET_USD=10 nextf
expect "next holds at the monthly budget"                              test "$(val action): $(val reason)" = 'hold: the agent spend has reached 10 USD of the 10 USD budget this month; 1 unpriced run is not in that sum'
mv "$WORK/api/_repos_o_r_check-runs_3001_annotations" "$WORK/api/notes"
CAP=3 CEIL=48 nextf
expect "an unreadable spend holds"                                     test "$(val action): $(val reason)" = "hold: could not read this month's agent spend"
mv "$WORK/api/notes" "$WORK/api/_repos_o_r_check-runs_3001_annotations"
api graphql-suites '{"data":{"nodes":[null]}}'
CAP=3 CEIL=48 nextf
expect "so does a run the token cannot see, though the query itself succeeds" \
  test "$(val action): $(val reason)" = "hold: could not read this month's agent spend"
rm "$WORK/api/graphql-suites"

cp "$WORK/api/_repos_o_r_actions_workflows_21_runs" "$WORK/runs.bak"
runs 21 "$(run 301 issue-implement success issues main 'Any issue' 2026-11-03T00:00:00Z | jq -c '.check_suite_node_id = null')"
CAP=3 CEIL=48 nextf
expect "and a run listed with no check suite"                          test "$(val action): $(val reason)" = "hold: could not read this month's agent spend"
mv "$WORK/runs.bak" "$WORK/api/_repos_o_r_actions_workflows_21_runs"

# A busy month: 420 runs of three agent workflows, 120 of them skipped. Each of the
# other 300 has two annotated jobs (runner-report's notice alone, and an agent's of
# 0.1 USD) and a quiet one. One call per run and per job would be over 900.
cp -R "$WORK/api" "$WORK/api.bak"
api /repos/o/r/actions/workflows '{"workflows":[{"id":22},{"id":31},{"id":32},{"id":33}]}'
jq -nr '
  def file($p; $v): "\($p | gsub("/"; "_"))\t\($v | tojson)";
  def note($t; $m): {title: $t, message: $m};
  (range(0; 3) as $w | file("/repos/o/r/actions/workflows/\(31 + $w)/runs"; {workflow_runs: [range(0; 140) | (5000 + $w * 1000 + .) as $s
     | {check_suite_id: $s, check_suite_node_id: "CS_\($s)", conclusion: (if . < 40 then "skipped" else "success" end),
        referenced_workflows: [{path: "dodi-smart/.github/.github/workflows/pr-review.yml@refs/tags/v1"}]}]})),
  (range(0; 3) as $w | range(40; 140) | (5000 + $w * 1000 + .) as $s
   | file("/repos/o/r/check-suites/\($s)/check-runs"; {check_runs: [range(1; 4) | {id: ($s * 10 + .), output: {annotations_count: (if . == 3 then 0 else 1 end)}}]}),
     file("/repos/o/r/check-runs/\($s)1/annotations"; [note("Runner"; "light")]),
     file("/repos/o/r/check-runs/\($s)2/annotations"; [note("Agent run"; "stage=review model=m turns=1 cost=0.1 priced=table wall=1 pr=\($s) (r)")]))' |
  while IFS=$'\t' read -r f v; do printf '%s' "$v" > "$WORK/api/$f"; done
rm "$WORK/api/.calls"
CAP=3 CEIL=48 nextf
expect "a month of 300 agent runs is summed whole"                     test "$(val action) $(val spend)" = 'dispatch 30'
# 2 for the PRs and issues, 1 + 4 for the workflows, 6 pages of runs, 6 batches of 50.
expect "in 19 calls, not one per run and job"                          test "$(grep -c . "$WORK/api/.calls")" -le 19
expect "and none of them opens a run on its own"                       bash -c '! grep -q "check-suites/" "$1"' _ "$WORK/api/.calls"

# A list past GitHub's 1,000 is read in halves of its days, so the oldest runs
# still count, and one day that is too long holds.
cp -R "$WORK/api" "$WORK/api.month"
many() { jq -nc --argjson n "$1" --arg d "$2" '{workflow_runs: ([range(0; $n) | {check_suite_node_id: "x", conclusion: "skipped", created_at: "2026-11-20T00:00:00Z",
    referenced_workflows: [{path: "dodi-smart/.github/.github/workflows/pr-review.yml@refs/tags/v1"}]}]
  + [{check_suite_node_id: "CS_5040", conclusion: "success", created_at: $d}])}'; }
api /repos/o/r/actions/workflows '{"workflows":[{"id":31}]}'
api /repos/o/r/actions/workflows/31/runs "$(many 1000 2026-11-02T00:00:00Z)"
CAP=3 CEIL=48 nextf
expect "a run past GitHub's 1,000 for one list still counts"           test "$(val action) $(val spend)" = 'dispatch 0.1'
api /repos/o/r/actions/workflows/31/runs "$(many 1000 2026-11-20T00:00:00Z)"
CAP=3 CEIL=48 nextf
expect "one day with more than that holds"                             test "$(val action): $(val reason)" = "hold: could not read this month's agent spend"
rm -rf "$WORK/api"; mv "$WORK/api.month" "$WORK/api"

# What a batch cannot hold is read over REST, that suite alone: 11 jobs with the
# notice on the last (5045), and 51 notes with it last (6045).
api /repos/o/r/check-suites/5045/check-runs "$(jq -nc '{check_runs: [range(1; 12) | {id: (9000 + .), output: {annotations_count: (if . == 11 then 1 else 0 end)}}]}')"
api /repos/o/r/check-runs/9011/annotations "[$(note 'stage=x model=m turns=1 cost=3 priced=table wall=1 (x)')]"
api /repos/o/r/check-runs/60452/annotations "$(jq -c --argjson n "$(note 'stage=x model=m turns=1 cost=4 priced=table wall=1 (x)')" -n '[range(0; 50) | {title: "Runner", message: "x"}] + [$n]')"
rm "$WORK/api/.calls"
CAP=3 CEIL=48 nextf
expect "a run with more jobs or notes than a batch holds is still counted whole" test "$(val spend)" = 36.8
expect "and only such a run is opened on its own" \
  test "$(grep -oE 'check-suites/[0-9]+' "$WORK/api/.calls" | paste -sd ' ' -)" = 'check-suites/5045 check-suites/6045'
rm "$WORK/api/_repos_o_r_check-runs_9011_annotations"
CAP=3 CEIL=48 nextf
expect "and it holds when that read fails"                             test "$(val action): $(val reason)" = "hold: could not read this month's agent spend"
rm -rf "$WORK/api"; mv "$WORK/api.bak" "$WORK/api"
CAP=3 CEIL=36 nextf
expect "next holds at the ceiling"                                     test "$(val action)" = hold
rm "$WORK/api/graphql-issues"
nextf
expect "the PRs alone at the cap hold before the issues are read"      test "$(val action) $(val wip): $(val reason)" = 'hold 2: 2 agent PRs open: the WIP cap is 2'
CAP=3 nextf
expect "an unreadable issue list holds"                                test "$(val action): $(val reason)" = 'hold: could not read the open issues'
api graphql-prs "{\"data\":{\"repository\":{\"pullRequests\":{\"nodes\":[
  $(gp 20 app false 'Closes #5' '[{"author":{"__typename":"User","login":"person"}}]' 2026-11-11T00:00:00Z)]}}}}"
CAP=3 CEIL=1 nextf
expect "a PR a person reviewed waits no more"                          test "$(val review-wait-h)" = ''
rm -rf "$WORK/api"
for v in false '' TRUE yes; do
  DISPATCH="$v" nextf
  expect "FACTORY_DISPATCH='$v' holds before any read (the stub has no answers)" \
    test "$(val action): $(val reason)" = "hold: FACTORY_DISPATCH is \"$v\", not \"true\""
done
BUDGET_USD='' nextf
expect "an unset FACTORY_BUDGET_USD holds before any read"             test "$(val reason)" = 'FACTORY_BUDGET_USD is not set: with no monthly budget nothing is dispatched'
BUDGET_USD='lots' nextf
expect "a FACTORY_BUDGET_USD that is not a number holds"               test "$(val reason)" = 'FACTORY_BUDGET_USD "lots" is not a number of USD'
mkdir -p "$WORK/api"
for bad in 'x' '-1'; do
  CAP="$bad" nextf
  expect "a wip-cap of '$bad' holds"                                   test "$(val action)" = hold
done

# 8. state: implement moves Triage state off Plan ready, with the repository's own ids.
rm -rf "$WORK/api"; mkdir -p "$WORK/api"
api graphql-fields '{"data":{"repository":{"issue":{"id":"I_5"},"issueFields":{"nodes":[
  {"id":"F_mode","name":"Agent mode","options":[{"id":"O_auto","name":"Autonomous"}]},
  {"id":"F_ts","name":"Triage state","options":[{"id":"O_pr","name":"Plan ready"},{"id":"O_bl","name":"Blocked"}]}, {}]}}}}'
api graphql-mutation '{"data":{}}'
statef() {
  : > "$WORK/out"
  env -i PATH="$WORK/bin:$PATH" HOME="$WORK" STUB_API="$WORK/api" REPO=o/r ISSUE=5 STATE="$1" \
    GITHUB_OUTPUT="$WORK/out" bash "$F" state > "$WORK/log" 2>&1
}
statef Blocked
expect "state writes the Triage state option by the repository's ids" \
  grep -q 'issueId:"I_5", issueFields:\[{fieldId:"F_ts", singleSelectOptionId:"O_bl"}\]' "$WORK/api/mutations.log"
expect "and says it was written"                                      test "$(val written)" = true
rm "$WORK/api/mutations.log"
statef 'Ready for agent'
expect "an option the repository lacks is not written"                test ! -f "$WORK/api/mutations.log"
expect "and says why, without failing"                                grep -q 'no Triage state option "Ready for agent"' <<<"$(val written)"
rm "$WORK/api/graphql-mutation"
statef Blocked
expect "a refused write says so, without failing"                     test "$(val written)" = 'false: the write was refused'
rm "$WORK/api/graphql-fields"
statef Blocked
expect "unreadable fields say so, without failing"                    test "$(val written)" = 'false: the issue fields could not be read'

# 9. blockers: the cross-repo dependencies triage names, checked before anything links.
blk() { REPO=o/r bash "$F" blockers 2>"$WORK/err"; }
body=$'### Plan\n\n```blocked-by\n[{"repo":"old","number":1}]\n```\nlater\n```blocked-by\n[{"repo":"api","number":12},{"repo":"o/web","title":"  feat: refunds ","plan":"POST /refunds"}]\n```\n'
expect "the newest block wins, and names normalise to owner/repo" \
  test "$(blk <<<"$body")" = '[{"repo":"o/api","number":12},{"repo":"o/web","title":"feat: refunds","plan":"POST /refunds"}]'
expect "no block is no blockers"                                       test "$(blk <<<'just a plan')" = '[]'
for bad in '[{"repo":"api"}]' '[{"repo":"api","number":0}]' '[{"number":3}]' '{"repo":"api","number":1}' 'not json'; do
  expect "a bad block fails as a whole: $bad" bash -c '! printf "\`\`\`blocked-by\n%s\n\`\`\`\n" "$1" | REPO=o/r bash "$2" blockers >/dev/null 2>&1' _ "$bad" "$F"
done

# The names come from an agent, and the next step mints a write token for them.
long=$(printf 'a%.0s' {1..101})
for bad in 'x/api' 'o/x/api' 'a b' 'api\n' 'api\nweb' 'api,web' '.' '..' '' '*' '$(id)' 'api::' "$long"; do
  body=$(printf '```blocked-by\n[{"repo":"%s","number":1},{"repo":"api","number":2}]\n```' "${bad//\\/\\\\}")
  expect "an unusable repo name is set apart, and the good one stays: ${bad:0:12}" \
    test "$(blk <<<"$body" | jq -c '[.[] | has("refused")], .[1]' | paste -sd' ' -)" = '[true,false] {"repo":"o/api","number":2}'
done
expect "a refused name is one short line"                              test "$(blk <<<"$body" | jq -r '.[0].refused' | wc -c | tr -d ' ')" = 81

# 10. link: the blockers become issue dependencies; a missing one is filed once.
L="$WORK/link"; rm -rf "$L"; mkdir -p "$L/bin" "$L/api"
cat > "$L/bin/gh" <<'STUB'
#!/usr/bin/env bash
# gh api [-X M] PATH [-f k=v]... [--jq E]: answer from $LDIR/api/<METHOD>_<path>, log every call.
m=GET; path=''; jqx=''
shift
while [ $# -gt 0 ]; do
  case "$1" in
    -X) m="$2"; shift ;;
    -f|-F) printf '  %s\n' "$2" >> "$LDIR/calls"; shift ;;
    --jq) jqx="$2"; shift ;;
    --paginate) ;;
    *) path="$1" ;;
  esac; shift
done
printf '%s %s\n' "$m" "$path" >> "$LDIR/calls"
f="$LDIR/api/${m}_$(printf '%s' "${path%%\?*}" | tr '/' '_')"
[ -f "$f" ] || exit 1
if [ -n "$jqx" ]; then jq -r "$jqx" "$f"; else cat "$f"; fi
STUB
chmod +x "$L/bin/gh"
la() { printf '%s' "$3" > "$L/api/${1}_$(printf '%s' "$2" | tr '/' '_')"; }
linkf() { # linkf [VAR=value ...]
  : > "$WORK/out"; : > "$L/calls"
  env -i PATH="$L/bin:$PATH" HOME="$WORK" LDIR="$L" REPO=o/mob ISSUE=4 AUTHORS='claude[bot] app[bot]' \
    GITHUB_OUTPUT="$WORK/out" "$@" bash "$F" link > "$WORK/log" 2>&1
}
blockbody=$'### Plan\n```blocked-by\n[{"repo":"api","number":7},{"repo":"api","title":"feat: refunds","plan":"POST /refunds"},{"repo":"api","number":8}]\n```'
la GET /repos/o/mob/issues/4/comments "$(jq -nc --arg b "$blockbody" '[{user:{login:"someone"},body:"```blocked-by\n[{\"repo\":\"api\",\"number\":99}]\n```",html_url:"u0"},
  {user:{login:"app[bot]"},body:$b,html_url:"https://x/c1"}]')"
la GET /repos/o/mob/issues/4/dependencies/blocked_by '[{"number":8,"repository_url":"https://api.github.com/repos/o/api"}]'
la GET search/issues '{"items":[{"number":3,"title":"feat: other"}]}'
la POST /repos/o/mob/issues/4/comments '{}'
la GET /repos/o/api/issues/7 '{"id":700}'
la POST /repos/o/mob/issues/4/dependencies/blocked_by '{}'
la POST /repos/o/api/issues/7/comments '{}'
linkf
expect "link applies each blocker an agent named, skipping one already linked" \
  test "$(val linked)|$(val missing)|$(val failed)" = 'o/api#7 o/api#8|1|'
expect "a person's block is not read"                                  bash -c '! grep -q "issues/99" "$1"' _ "$L/calls"
expect "the links are made by the blocker's id"                        test "$(grep -c '^  issue_id=700$' "$L/calls")" = 1
expect "a missing blocker is never filed"                 bash -c '! grep -qx "POST /repos/o/api/issues" "$1"' _ "$L/calls"
expect "but listed for a person, with its plan"                        grep -q 'POST /refunds' "$L/calls"
expect "and the blocker hears where the plan is"                       grep -q 'POST /repos/o/api/issues/7/comments' "$L/calls"
expect "the missing list carries a marker naming the plan"              grep -q 'missing-blockers https://x/c1' "$L/calls"
saved=$(cat "$L/api/GET__repos_o_mob_issues_4_comments")
la GET /repos/o/mob/issues/4/comments "$(jq -c '. + [{user:{login:"app[bot]"},body:"<!-- missing-blockers https://x/c1 -->",html_url:"m"}]' <<<"$saved")"
linkf
expect "and is not posted again for the same plan"                     bash -c '! grep -q "POST /repos/o/mob/issues/4/comments" "$1"' _ "$L/calls"
la GET /repos/o/mob/issues/4/comments "$(jq -c '. + [{user:{login:"app[bot]"},body:"### Plan\nno other repo now",html_url:"c2"}]' <<<"$saved")"
linkf
expect "a newer plan with no block links nothing"                      test "$(val linked)|$(val missing)" = '|0'
la GET /repos/o/mob/issues/4/comments "$(jq -c '. + [{user:{login:"app[bot]"},body:"### Questions for the team\n1. which?",html_url:"c3"}]' <<<"$saved")"
linkf
expect "but a questions-only comment leaves the plan standing"         test "$(val linked)" = 'o/api#7 o/api#8'
la GET /repos/o/mob/issues/4/comments "$saved"
la GET search/issues '{"items":[{"number":31,"title":"FEAT: Refunds"}]}'
la GET /repos/o/api/issues/31 '{"id":3100}'
la POST /repos/o/api/issues/31/comments '{}'
linkf
expect "a blocker named by title is found by it and linked"            test "$(val linked)|$(val missing)" = 'o/api#7 o/api#31 o/api#8|0'
la GET search/issues '{"items":[]}'
la GET /repos/o/mob/issues/4/comments "$(jq -nc '[{user:{login:"app[bot]"},html_url:"c9",body:"### Plan\n```blocked-by\n[{\"repo\":\"api\",\"title\":\"feat: x\",\"plan\":\"one\\ntwo\"},{\"repo\":\"api\",\"number\":7}]\n```"}]')"
linkf
expect "a plan over two lines is one line of the list, and the rest still link" \
  test "$(val linked)|$(val missing)|$(grep -c 'feat: x. one two' "$L/calls")" = 'o/api#7|1|1'
la GET /repos/o/mob/issues/4/comments "$saved"; la GET search/issues '{"items":[{"number":31,"title":"FEAT: Refunds"}]}'
rm "$L/api/POST__repos_o_mob_issues_4_dependencies_blocked_by"
linkf
expect "a refused link is reported, not fatal"                         test "$(val failed)" = 'o/api#7 o/api#31'
la GET search/issues '{"items":[]}'
la GET /repos/o/api/issues '[{"number":31,"title":"feat: refunds"}]'
la POST /repos/o/mob/issues/4/dependencies/blocked_by '{}'
linkf
expect "an issue search has not indexed yet is found in the newest list" test "$(val linked)|$(val missing)" = 'o/api#7 o/api#31 o/api#8|0'
rm "$L/api/GET__repos_o_api_issues"
linkf BLOCKER_REPOS=web
expect "a repo outside blocker-repos is refused, never linked"         test "$(val linked)|$(val failed)" = '|o/api:not-allowed o/api:not-allowed o/api:not-allowed'
mv "$L/api/GET_search_issues" "$L/search"
la POST /repos/o/mob/issues/4/dependencies/blocked_by '{}'
linkf
expect "a failed title search is a failure, not a missing issue"       test "$(val missing)|$(val failed)" = '0|o/api:feat: refunds'
mv "$L/search" "$L/api/GET_search_issues"
say() { la GET /repos/o/mob/issues/4/comments "$(jq -nc --arg b "$1" '[{user:{login:"app[bot]"},html_url:"u",body:("```blocked-by\n" + $b + "\n```")}]')"; }
say '[{"repo":"api"}]'
linkf
expect "a bad block links nothing"                                     test "$(val failed)" = block
say '[{"repo":"x/api","number":1},{"repo":"api","number":7}]'
linkf
expect "a refused name is reported, and the good one still links"      test "$(val linked)|$(val failed)" = 'o/api#7|"x/api":not-a-repo'
say '[{"repo":"API","number":7}]'
la GET /repos/o/API/issues/7 '{"id":700}'
linkf BLOCKER_REPOS='web api'
expect "blocker-repos matches a name in any case, as GitHub does"      test "$(val linked)" = 'o/API#7'
say '[{"repo":"API","number":8}]'
linkf
expect "and so does the check for a link that is there already"        test "$(val linked)|$(val failed)" = 'o/API#8|'

# 11. blocker-repos: which repos the write token is minted for. One name GitHub
# refuses fails the whole mint, so each is looked up in the installation first.
la GET /installation/repositories '{"repositories":[{"full_name":"o/mob"},{"full_name":"o/api"},{"full_name":"o/Web"},{"full_name":"o/r1"},
  {"full_name":"o/r2"},{"full_name":"o/r3"},{"full_name":"o/r4"},{"full_name":"x/elsewhere"}]}'
minted() { # minted JSON [VAR=value ...]: the repos output, with the log in $WORK/log
  printf '### Plan\n```blocked-by\n%s\n```\n' "$1" > "$WORK/plan.md"; shift
  : > "$WORK/out"; : > "$L/calls"
  env -i PATH="$L/bin:$PATH" HOME="$WORK" LDIR="$L" REPO=o/mob ISSUE=4 PLAN_FILE="$WORK/plan.md" GITHUB_OUTPUT="$WORK/out" "$@" \
    bash "$F" blocker-repos > "$WORK/log" 2>&1
  rc=$?
}
named() { jq -nc '[$ARGS.positional[] | {repo: ., number: 1}]' --args "$@"; }
minted "$(named api web api o/api)"
expect "the repos the plan names, once each, as GitHub spells them"    test "$rc|$(val repos)" = '0|api Web'
expect "with nothing to report"                                        bash -c '! grep -q ::warning "$1"' _ "$WORK/log"
minted "$(named api gone x/elsewhere elsewhere 'a b')"
expect "a missing, foreign or malformed name stops no good one"        test "$rc|$(val repos)" = '0|api'
for n in 'gone' 'elsewhere' '"x/elsewhere"' '"a b"'; do
  expect "and is reported: $n"                                         grep -qF "::warning title=blocker-repos::$n " "$WORK/log"
done
minted "$(named $'x\n::error::forged' api)"
expect "a name cannot write a log command of its own"                  test "$(val repos)|$(grep -c '^::error' "$WORK/log")" = 'api|0'
minted "$(named api web r1 r2 r3 r4)"
expect "at most five repos"                                            test "$(val repos)" = 'api Web r1 r2 r3'
expect "and the rest are reported"                                     grep -qF '::warning title=blocker-repos::r4 ' "$WORK/log"
minted "$(named api web)" BLOCKER_REPOS='WEB other'
expect "blocker-repos stays the allow-list"                            test "$(val repos)" = Web
expect "and what it refuses is reported"                               grep -qF '::warning title=blocker-repos::api ' "$WORK/log"
minted "$(named gone)"
expect "no usable name is an empty list, not a failure"                test "$rc|$(val repos)" = '0|'
minted 'not json'
expect "nor is a block that does not parse"                            test "$rc|$(val repos)" = '0|'
expect "which is reported"                                             grep -q '::warning title=blocker-repos::' "$WORK/log"
expect "and asks GitHub nothing"                                       test ! -s "$L/calls"
rm "$L/api/GET__installation_repositories"
minted "$(named api)"
expect "an installation that cannot be read mints for nothing"         test "$rc|$(val repos)" = '0|'
expect "and says so"                                                   grep -q '::warning title=blocker-repos::' "$WORK/log"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
