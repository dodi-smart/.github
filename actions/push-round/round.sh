#!/usr/bin/env bash
# Push one round of an agent's commits to a pull request branch, or refuse it.
# The agent commits and never pushes; this checks what it committed, rewrites
# the round as ONE commit by a fixed identity with a round trailer, and pushes
# it with the App token. Three phases. relock runs the pull request's own
# dependency tooling, so it belongs in a job that holds no secret:
#
#   relock regenerate the lockfiles a round's version changes need, and commit
#          them on top of it. Run by actions/push-round/relock, whose `ask`
#          mode (`needs-relock`) says whether there is anything to do.
#   check  every refusal, then take relock's lockfiles from RELOCK_REF. No
#          token, and nothing from the round is executed. Outputs ready,
#          refused, record (the refusal's durable marker), recorded (whether a
#          recorded path changed).
#   push   squash, trailers, push. Refuses a branch that moved.
#
# `record KIND ROUND [HITS]` prints a refusal's marker, for factory.sh's
# round 0. `trailers` prints the replaced commits' trailers a round keeps, for push
# and for the factory's round 0, so one rule decides it.
#
# MERGE=true is the one other kind of round: the update job's one merge of the
# base into a conflicted branch, first parent BASE_SHA, amended in place and
# never squashed. Only the paths the resolution changed count as the round's.
#
# A round is refused, never forced, when:
#   - ALLOWED is not true (the caller's own precondition, DENIED_WHY says why)
#   - HEAD_REF is the default branch, main, master or develop: the App bypasses
#     the rulesets there, so nothing else would stop the push
#   - the round cap is reached
#   - a commit carries an author outside AGENT_EMAILS
#   - the range holds a merge commit (a soft reset across one would squash the
#     base's changes into the round), or MERGE=true and HEAD is not one merge
#     of the base onto BASE_SHA
#   - a commit touches a path matching REFUSE_PATHS (lockfiles; a holdout list)
#   - guard.sh finds the round weakening a test or touching a gate file
#     (a workflow, the merge gate, lint, test-runner or coverage config). Every
#     round, no input turns it off; a merge round is checked for gate files on
#     what its resolution changed. With HOLD_GATE_FILES=true, a round whose
#     ONLY findings are gate files is not refused whole: those paths are put
#     back to BASE_SHA, their diff is written to HELD_PATCH for a person, and
#     the rest goes on through every check below (`held` names the paths). A
#     gate file is still never pushed, and a weakened test still refuses all
#   - a commit removes or rewrites a line that a commit in KEEP_RANGE not by
#     AUTHOR_EMAIL added (the dependency bot's chosen versions), or that
#     cannot be told because a diff cannot be read
#   - a path matching RECORD_PATHS changed with no usable entry in RECORDS
#   - one changed beside a lockfile LOCK regenerates and RELOCK_REF is missing,
#     or RELOCK_REF differs from the round in anything but a LOCKFILES path
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# check and push then call its isolate_checkout before any other git.
# shellcheck source=/dev/null  # hk lints the files in batches
. "$HERE/clean-git.sh"
# Only clean-git.sh is ever handed the token, so no child process inherits it.
TOKEN="${APP_TOKEN:-}"; export -n TOKEN; unset APP_TOKEN
out() { echo "$1" >> "$GITHUB_OUTPUT"; }
# refuse KIND WHY [HITS]: every refusal also writes `record`, the durable,
# metadata-only line a caller appends to its hand-off comment (see record).
refuse() {
  git reset -q --hard HEAD
  out "refused=$2"
  out "record=$(record "$1" "$(( ${ROUNDS:-0} + 1 ))" "${3:-}")"
  echo "::warning title=Round not pushed::$2"
  exit 0
}

# record KIND ROUND [HITS]: one HTML comment that a consuming repo's factory
# checks and the factory scorecard count refusals by:
#
#   <!-- dodi-factory:refusal {"v":1,"kind":"guard","round":2,"rules":{"deletes_test":1},"findings":1} -->
#
# Metadata only: a kind, the round it would have been, and for the guard the
# rule ids it found and how many. Never a path, a line or the reason's text,
# so anyone who can read the PR can count it without reading the change.
# Kinds: precondition cap merge-shape author refuse-path guard guard-error
# keep-range record lock moved token; from factory.sh round 0 also exists;
# and from factory.sh merge `conflict`, a merge it would not resolve. A reader keys on `v` and skips a kind it does not know. Callers post
# it with the org App's token, the one login a reader trusts it from.
# HITS is guard.sh's findings, one `kind<TAB>path<TAB>what` line each (its
# --kinds output), counted by the kind and never by the wording. A line with
# no kind counts as `other`.
record() {
  local kind="$1" round="$2"
  printf '<!-- dodi-factory:refusal %s -->' "$(awk -F'\t' 'NF { print (NF > 1 ? $1 : "other") }' <<<"${3:-}" \
    | jq -Rnc --arg kind "$kind" --argjson round "$round" '
    [inputs | select(length > 0)] | group_by(.) | map({(.[0]): length}) | add // {}
    | {v: 1, kind: $kind, round: $round, rules: ., findings: ([.[]] | add // 0)}')"
}
oneline() { tr '\n' ' ' | sed 's/ *$//'; }

check() {
  isolate_checkout
  git reset -q --hard HEAD   # uncommitted edits are not part of a round
  out ready=false
  if [ "$(git rev-list --count "$BASE_SHA..HEAD")" = 0 ]; then echo "no commits"; exit 0; fi
  [ "${ALLOWED:-}" = true ] || refuse precondition "${DENIED_WHY:-the caller precondition was not met}"
  case "$HEAD_REF" in
    "${DEFAULT_BRANCH:-main}"|main|master|develop)
      refuse precondition "$HEAD_REF is a long-lived branch, and it changes only through a pull request" ;;
  esac
  [ "$ROUNDS" -lt "${MAX_ROUNDS:-2}" ] || refuse cap "round cap of ${MAX_ROUNDS:-2} reached"
  local fp=''
  if [ "${MERGE:-}" = true ]; then
    # Those checks diff all of BASE..HEAD, which here includes the base's own changes.
    [ -z "${KEEP_RANGE:-}${RECORD_PATHS:-}${LOCK:-}" ] \
      || refuse merge-shape "a merge round takes no keep-range, record-paths or lock"
    [ "$(git rev-list --parents -n 1 HEAD | awk '{ print NF }')" = 3 ] && [ "$(git rev-parse HEAD^1)" = "$(git rev-parse "$BASE_SHA")" ] \
      || refuse merge-shape "a merge round is a merge commit whose first parent is the head it started from"
    fp=--first-parent   # the base's own commits come in by the second parent
  else
    [ -z "$(git rev-list --merges "$BASE_SHA..HEAD")" ] \
      || refuse merge-shape "a round may not contain a merge commit; only the update job merges"
  fi
  others=$(git log ${fp:+"$fp"} --format='%ae' "$BASE_SHA..HEAD" | grep -vxF -f <(printf '%s' "$AGENT_EMAILS") || true)
  [ -z "$others" ] || refuse author "a commit carries another author: $(printf '%s' "$others" | oneline)"
  if [ "${MERGE:-}" = true ]; then
    # Paths the resolution changed: HEAD differs from both parents.
    changed=$(comm -12 <(git diff --name-only --no-renames HEAD^1 HEAD | sort) <(git diff --name-only --no-renames HEAD^2 HEAD | sort) | "$HERE/raw-paths.sh")
  else
    # --no-renames: a rename lists its old path too, or it would hide one.
    changed=$(git diff --name-only --no-renames "$BASE_SHA" HEAD | "$HERE/raw-paths.sh")
  fi
  if [ -n "${REFUSE_PATHS:-}" ]; then
    hit=$(printf '%s\n' "$changed" | grep -E "$REFUSE_PATHS" || true)
    [ -z "$hit" ] || refuse refuse-path "a commit touched a path it may not: $(printf '%s' "$hit" | oneline)"
  fi
  if [ "${HOLD_GATE_FILES:-}" = true ] && [ "${MERGE:-}" != true ]; then
    hold_gate_files
    changed=$(git diff --name-only --no-renames "$BASE_SHA" HEAD | "$HERE/raw-paths.sh")
    if [ -z "$changed" ]; then echo "only gate files changed, and they are held"; exit 0; fi
  fi
  guard "$changed"
  if [ -n "${KEEP_RANGE:-}" ]; then
    # The lines another author's commits in the range added: a round may sit
    # beside them, never replace them.
    kept=$(git log --format='%H %ae' "$KEEP_RANGE" \
             | while read -r c e; do [ "$e" = "$AUTHOR_EMAIL" ] || git show --format= --name-only --no-renames "$c" || exit 1; done | "$HERE/raw-paths.sh" | sort -u)
    while read -r f; do
      [ -n "$f" ] || continue
      grep -qxF "$f" <<<"$kept" || continue
      # Read first, on their own: a diff that fails is not an empty one.
      { added=$(git diff --text "${KEEP_RANGE%%..*}" "${KEEP_RANGE##*..}" -- "$f") \
        && removed=$(git diff --text "$BASE_SHA" HEAD -- "$f"); } \
        || refuse keep-range "the changes to $f could not be read, so another author's lines cannot be protected"
      added=$(sed -n 's/^+//p' <<<"$added" | grep -v '^++' || true)
      removed=$(sed -n 's/^-//p' <<<"$removed" | grep -v '^--' || true)
      if [ -n "$added" ] && [ -n "$removed" ] && grep -qxF -f <(printf '%s\n' "$added") <<<"$removed"; then
        refuse keep-range "a commit changed a line another author set, in $f"
      fi
    done <<<"$changed"
  fi
  recorded=$(printf '%s\n' "$changed" | grep -E "${RECORD_PATHS:-^$}" || true)
  if [ -n "$recorded" ]; then
    [ -n "$(record_lines)" ] || refuse record "$(printf '%s' "$recorded" | oneline) changed with no record in $(basename "$RECORDS")"
    take_lockfiles
  fi
  out ready=true
  out "recorded=$([ -n "$recorded" ] && echo true || echo false)"
}

# `name from -> to` per usable entry in RECORDS. The agent wrote the file and a
# line of it becomes a commit trailer, so each field is one short printable
# string: a line break in one would write a trailer of the agent's choosing.
record_lines() {
  jq -r 'def f: (strings, numbers) | tostring | select(length > 0 and length <= 200 and (test("[[:cntrl:]]") | not));
    arrays[] | objects | "\(.name | f) \(.from | f) -> \(.to | f)"' "$RECORDS" 2>/dev/null || true
}

# The lockfiles relock regenerated, as one more commit of the round. relock ran
# code from the pull request, so nothing else is taken from it: a ref that
# differs from the round in any other path refuses.
take_lockfiles() {
  [ -n "$(relock_dirs)" ] || return 0
  local changed other
  git rev-parse -q --verify "${RELOCK_REF:-}^{commit}" >/dev/null \
    || refuse lock "the lockfiles were not regenerated ($LOCK did not finish)"
  changed=$(git diff --name-only --no-renames HEAD "$RELOCK_REF" | "$HERE/raw-paths.sh")
  [ -n "$changed" ] || return 0
  other=$(grep -vE "$LOCKFILES" <<<"$changed" || true)
  [ -z "$other" ] || refuse lock "the lock command changed more than lockfiles: $(printf '%s' "$other" | oneline)"
  git read-tree -u --reset "$RELOCK_REF"
  commit_lockfiles
}
commit_lockfiles() {
  GIT_COMMITTER_NAME="$AUTHOR_NAME" GIT_COMMITTER_EMAIL="$AUTHOR_EMAIL" \
    git commit -q --author="$AUTHOR_NAME <$AUTHOR_EMAIL>" -m "chore(deps): regenerate lockfiles"
}

# The test-weakening guard, for every round here and round 0 in factory.sh
# (`round.sh guard ARGS...`), so one rule words the refusal. Sets `why` (why a
# round is refused) and `hits` (guard.sh's findings with their kinds, one
# `kind<TAB>path<TAB>what` line each, for the record and hold_gate_files) and
# returns 1 on findings, 2 when the guard could not run: a broken guard may
# only refuse more.
guard_refusal() {
  local rc=0
  why=''
  hits=$("$HERE/guard.sh" --kinds "$@") || rc=$?
  case "$rc" in
    0) hits=''; return 0 ;;
    1) why="a round may not weaken a test or touch a gate file: $(hit_prose <<<"$hits" | paste -sd ';' - | sed 's/;/; /g')"
       return 1 ;;
    *) hits=''; why="the test guard could not run (exit $rc), so the round is refused"; return 2 ;;
  esac
}
# hit_prose < HITS: each finding as guard.sh words it, `path: what`. A path
# never holds a tab: raw-paths.sh leaves one escaped.
hit_prose() { awk -F'\t' 'NF { print $2 ": " $3 }'; }
guard() {
  local why hits rc=0
  if [ "${MERGE:-}" = true ]; then
    guard_refusal --paths <<<"$1" || rc=$?
  else
    guard_refusal "$BASE_SHA" HEAD || rc=$?
  fi
  case "$rc" in
    0) ;;
    1) refuse guard "$why" "$hits" ;;
    *) refuse guard-error "$why" ;;
  esac
}

# Gate files a round may not push, split off instead of refusing the round
# whole. Only when every guard finding is a gate file: a round that also
# weakens a test is refused by guard() below exactly as before. The held paths
# go back to their BASE_SHA state in one commit of the round's author, marked
# with a HOLD_TRAILER trailer (the squash folds it in, and its subject is never
# the round's), and their diff is kept in HELD_PATCH for the caller to show a
# person. Nothing here pushes a gate file or relaxes a rule.
HOLD_TRAILER='Push-Round-Hold'
hold_gate_files() {
  local why hits rc=0 p paths
  local -a held=()
  guard_refusal "$BASE_SHA" HEAD || rc=$?
  [ "$rc" = 1 ] || return 0     # clean, or the guard broke: guard() decides
  # Only when every finding is a gate file: then their paths are held.
  paths=$(awk -F'\t' '$1 != "touches_gate_file" { other = 1 } { print $2 } END { exit other }' <<<"$hits") || return 0
  mapfile -t held < <(sort -u <<<"$paths")
  [ "${#held[@]}" -gt 0 ] || return 0
  # A rename touching a held path is held whole: putting back only its gate
  # side would push the other side's deletion (or addition) on its own.
  mapfile -t held < <({ printf '%s\n' "${held[@]}"
    git diff -M --name-status "$BASE_SHA" HEAD | "$HERE/raw-paths.sh" \
      | awk -F'\t' -v h="$(printf '%s\n' "${held[@]}")" 'BEGIN { n = split(h, a, "\n"); for (i = 1; i <= n; i++) k[a[i]] = 1 }
                         $1 ~ /^R/ && ($2 in k || $3 in k) { print $2; print $3 }'; } | sort -u)
  HELD_PATCH="${HELD_PATCH:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/push-round-held.patch}"
  git diff --binary "$BASE_SHA" HEAD -- "${held[@]}" > "$HELD_PATCH"
  for p in "${held[@]}"; do
    if git cat-file -e "$BASE_SHA:$p" 2>/dev/null; then
      git checkout -q "$BASE_SHA" -- "$p"
    else
      git rm -q -f --ignore-unmatch -- "$p"
    fi
  done
  if ! git diff --cached --quiet; then
    GIT_COMMITTER_NAME="$AUTHOR_NAME" GIT_COMMITTER_EMAIL="$AUTHOR_EMAIL" \
      git commit -q --author="$AUTHOR_NAME <$AUTHOR_EMAIL>" -m 'chore: hold gate files for a person' -m "$HOLD_TRAILER: true"
  fi
  out "held=$(printf '%s\n' "${held[@]}" | oneline)"
  out "held-patch=$HELD_PATCH"
  echo "::notice title=Gate files held::$(printf '%s\n' "${held[@]}" | oneline) not pushed; the patch is for a person."
}

# The directories LOCK has to run in, one per line: for each version file the
# round changed, the nearest one at or above it that holds a lockfile. Empty
# when there is nothing to relock. The one rule for whether a round needs
# relock: the agent's job asks it (`needs-relock`) and check does. It reads the
# commits, never the files on disk, so both get one answer whatever the agent
# left uncommitted.
relock_dirs() {
  [ -n "${LOCK:-}" ] || return 0
  local f d changed
  changed=$(git diff --name-only --no-renames "$BASE_SHA" HEAD | "$HERE/raw-paths.sh" | grep -E "${RECORD_PATHS:-^$}" || true)
  has_lock() { grep -qE "$LOCKFILES" < <(git ls-tree HEAD "$1/" | awk -F'\t' '/^100/ { print $2 }' | "$HERE/raw-paths.sh"); }
  while read -r f; do
    [ -n "$f" ] || continue
    d=$(dirname "$f")
    until has_lock "$d" || [ "$d" = . ]; do d=$(dirname "$d"); done
    ! has_lock "$d" || printf '%s\n' "$d"
  done <<<"$changed" | sort -u
}

# Run LOCK in each of those and commit the result on the round. It starts from the tree check
# compares with, so gate files are put back the same way first. A lock command
# that fails fails the step, so its caller hands nothing on and check refuses;
# whatever else it changed is committed too, for check to name.
relock() {
  isolate_checkout
  git reset -q --hard HEAD
  [ "${HOLD_GATE_FILES:-}" != true ] || hold_gate_files
  local d dirs
  dirs=$(relock_dirs)
  while read -r d; do
    [ -n "$d" ] || continue
    echo "relock in $d: $LOCK"
    # LOCK is the caller's one command, split into words on purpose.
    # shellcheck disable=SC1090,SC2086
    ( unset GIT_CONFIG_GLOBAL; [ -z "${ENV_FILE:-}" ] || . "$ENV_FILE"; cd "$d" && $LOCK ) \
      || { echo "::error title=Lock command failed::$LOCK failed in $d."; exit 1; }
  done <<<"$dirs"
  git add -A
  git diff --cached --quiet || commit_lockfiles
}

# The trailers on the commits a round replaces, once each, minus the keys the
# loop counts or writes: a kept one would forge the round count or a bump
# record, and the hold's marker is this script's own. Keys compare
# case-insensitively, as git's do.
keep_trailers() {  # [REVS]: the commits to read, default the round's
  git log --reverse --format='%(trailers:only,unfold)' "${1:-$BASE_SHA..HEAD}" \
    | awk -v keys="Factory-Round Factory-Issue $HOLD_TRAILER ${TRAILER_KEY:-} ${RECORD_TRAILER:-}" '
        BEGIN { n = split(tolower(keys), k, " "); for (i = 1; i <= n; i++) drop[k[i]] = 1 }
        /^[[:space:]]*$/ || seen[$0]++ { next }
        { key = tolower($0); sub(/[[:space:]]*:.*/, "", key); sub(/^[[:space:]]+/, "", key); if (!(key in drop)) print }'
}

# Merge mode: the merge commit stays a merge. Its message is its own subject
# (commitlint's default ignores match `Merge ... into ...`), the round trailer,
# and the merge commit's OWN other trailers (a dependency update names the
# generated files it took from the base with one), never the base's commits'.
push_merge() {
  local trailers kept
  trailers="$TRAILER_KEY: $(( ROUNDS + 1 ))"
  kept=$(keep_trailers -1)
  [ -z "$kept" ] || trailers="$trailers"$'\n'"$kept"
  GIT_COMMITTER_NAME="$AUTHOR_NAME" GIT_COMMITTER_EMAIL="$AUTHOR_EMAIL" \
    git commit -q --amend --author="$AUTHOR_NAME <$AUTHOR_EMAIL>" -m "$(git log -1 --format=%s)" -m "$trailers"
}

push() {
  isolate_checkout
  out pushed=false
  if [ "${MERGE:-}" = true ]; then
    push_merge
  else
    push_squash
  fi
  [ -n "$TOKEN" ] || refuse token "GH_APP_CLIENT_ID is not set, and a GITHUB_TOKEN push starts no checks"
  url="https://x-access-token:${TOKEN}@github.com/${REPO}.git"
  remote=$("$HERE/clean-git.sh" ls-remote "$url" "refs/heads/$HEAD_REF" | cut -f1)
  [ "$remote" = "$BASE_SHA" ] || refuse moved "the branch moved since checkout"
  "$HERE/clean-git.sh" push -q "$url" "$(git rev-parse HEAD):refs/heads/$HEAD_REF"
  out pushed=true
  echo "::notice title=Round pushed::Round $(( ROUNDS + 1 )) to $HEAD_REF."
}

# The subjects of the round's commits, oldest first, skipping a commit that
# carries HOLD_TRAILER: its line starts with the trailer's value, every other
# line with the tab.
round_subjects() {
  git log --reverse --format="%(trailers:key=$HOLD_TRAILER,valueonly,separator=%x2C)%x09%s" "$BASE_SHA..HEAD" \
    | awk 'substr($0, 1, 1) == "\t" { print substr($0, 2) }'
}

push_squash() {
  local subjects
  subjects=$(round_subjects)
  first=${subjects%%$'\n'*}
  # Never an empty subject, even for a round whose every commit is marked.
  [ -n "$first" ] || first=$(git log --reverse --format=%s "$BASE_SHA..HEAD" | sed -n 1p)
  rest=$(tail -n +2 <<<"$subjects" | sed 's/^/- /')
  trailers="$TRAILER_KEY: $(( ROUNDS + 1 ))"
  if [ "${RECORDED:-}" = true ] && [ -n "${RECORD_TRAILER:-}" ]; then
    trailers="$trailers"$'\n'$(record_lines | awk -v k="$RECORD_TRAILER" '{ print k ": " $0 }')
  fi
  kept=$(keep_trailers)
  [ -z "$kept" ] || trailers="$trailers"$'\n'"$kept"
  args=(-m "$first")
  [ -n "$rest" ] && args+=(-m "$rest")
  [ -z "${HELD:-}" ] || args+=(-m "Held for a person, not pushed (gate files): $HELD")
  args+=(-m "$trailers")
  # The author is set outright, never read from git config: claude-code-action
  # rewrites that config. A bot's ignore list matches this exact author.
  git reset -q --soft "$BASE_SHA"
  GIT_COMMITTER_NAME="$AUTHOR_NAME" GIT_COMMITTER_EMAIL="$AUTHOR_EMAIL" \
    git commit -q --author="$AUTHOR_NAME <$AUTHOR_EMAIL>" "${args[@]}"
}

case "${1:-}" in
  needs-relock)
    isolate_checkout
    out "needed=$([ -n "$(relock_dirs)" ] && echo true || echo false)" ;;
  relock) relock ;;
  check) check ;;
  push)  push ;;
  trailers) keep_trailers ;;
  # Prints why; with GUARD_HITS set, also writes the findings there, for record.
  guard) shift; rc=0; guard_refusal "$@" || rc=$?
    [ -z "$why" ] || echo "$why"
    [ -z "${GUARD_HITS:-}" ] || printf '%s\n' "$hits" > "$GUARD_HITS"
    exit "$rc" ;;
  record) shift; record "$@"; echo ;;
  *) echo "usage: round.sh needs-relock|relock|check|push|trailers|guard|record" >&2; exit 2 ;;
esac
