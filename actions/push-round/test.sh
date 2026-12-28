#!/usr/bin/env bash
# Assert what push-round accepts, rewrites and refuses, in throwaway git repos.
# The push itself is never reached: with no App token the push phase refuses
# after it has written the round's commit, which is the part asserted here.
# The emails and stub bodies are single-quoted on purpose.
# shellcheck disable=SC2016
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/push-round-test.XXXXXX")"
trap '[ -n "${KEEP:-}" ] || rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }
expect() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

FIX_NAME='github-actions[bot]'
FIX_EMAIL='41898282+github-actions[bot]@users.noreply.github.com'
CLAUDE_EMAIL='41898282+claude[bot]@users.noreply.github.com'
AGENT_EMAILS="$(printf '%s\n%s' "$FIX_EMAIL" "$CLAUDE_EMAIL")"
LOCKS="$(cat "$HERE/../setup-stack/lockfiles.re")"
VERSIONS='(^|/)(package\.json|gradle/wrapper/gradle-wrapper\.properties|mise\.toml)$'

# A repo with the dependency bot's commit on a branch, as a job finds it after
# checkout. Sets BASE and leaves claude-code-action's identity in the config.
repo() {
  local r="$WORK/r"
  rm -rf "$r" "$WORK/origin.git" "$WORK/records.json"
  git init -q --bare -b main "$WORK/origin.git"
  git clone -q "$WORK/origin.git" "$r" 2>/dev/null
  git -C "$r" config user.name t; git -C "$r" config user.email t@example.com
  printf '{\n  "x": "1"\n}\n' > "$r/package.json"
  [ -n "${LOCKFILE:-}" ] && printf 'lock 1\n' > "$r/$LOCKFILE"
  git -C "$r" add -A; git -C "$r" commit -q -m init
  git -C "$r" push -q origin main
  git -C "$r" checkout -q -b renovate/x
  printf '{\n  "x": "2"\n}\n' > "$r/package.json"
  git -C "$r" add -A
  git -C "$r" -c user.name=renovate -c user.email=renovate@example.com commit -q -m 'chore(deps): bump x'
  BASE="$(git -C "$r" rev-parse HEAD)"
  git -C "$r" config user.name 'claude[bot]'
  git -C "$r" config user.email "$CLAUDE_EMAIL"
}
# commit EMAIL FILE [CONTENT] [TRAILERS]: a commit as the agent would leave it;
# TRAILERS is a paragraph of its own.
commit() {
  mkdir -p "$(dirname "$WORK/r/$2")"
  printf '%s\n' "${3:-$RANDOM}" > "$WORK/r/$2"
  git -C "$WORK/r" add -A
  git -C "$WORK/r" -c user.name=who -c "user.email=$1" commit -q -m "fix: adapt to x ($2)" ${4:+-m "$4"}
}
records() { printf '%s' "$1" > "$WORK/records.json"; }

# round [ROUNDS]: check, then push when ready, as the action chains them. A
# merge round takes no keep-range, record-paths or lock; KEEPR, RECP and LOCK
# set them anyway.
phase() {
  local kr="origin/main..$BASE" rp="$VERSIONS" lk='npm install --package-lock-only --ignore-scripts'
  [ -z "${MERGE:-}" ] || { kr=''; rp=''; lk=''; }
  ( cd "$WORK/r" && env -i PATH="${TOKEN:+$WORK/tokbin:}$WORK/bin:$PATH" HOME="$WORK" TMPDIR="$WORK" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
      AUTHOR_NAME="$FIX_NAME" AUTHOR_EMAIL="$FIX_EMAIL" AGENT_EMAILS="$AGENT_EMAILS" \
      ALLOWED="${ALLOWED-true}" DENIED_WHY="${DENIED_WHY:-}" BASE_SHA="$BASE" ROUNDS="${ROUNDS:-0}" MAX_ROUNDS=2 \
      REFUSE_PATHS="${REFUSE:-$LOCKS}" MERGE="${MERGE:-}" KEEP_RANGE="${KEEPR-$kr}" RECORD_PATHS="${RECP-$rp}" RECORDS="$WORK/records.json" \
      LOCK="${LOCK-$lk}" LOCKFILES="$LOCKS" ENV_FILE='' RELOCK_REF="${RREF-refs/handoff/relock}" \
      TRAILER_KEY=Deps-Verify-Round RECORD_TRAILER=Deps-Verify-Bump RECORDED="$(sed -n 's/^recorded=//p' "$WORK/out")" \
      HOLD_GATE_FILES="${HOLDGF:-}" HELD_PATCH="$WORK/held.patch" HELD="$(sed -n 's/^held=//p' "$WORK/out")" \
      HEAD_REF="${HEADREF:-renovate/x}" DEFAULT_BRANCH=trunk REPO=o/r APP_TOKEN="${TOKEN:-}" GITHUB_OUTPUT="$WORK/out" bash "$HERE/round.sh" "$1" ) >> "$WORK/log" 2>&1
}
# relocked: what the relock job hands on, as a ref beside the round. Its own
# exit status. The round's branch is left where it was.
relocked() {
  local tip rc=0
  : > "$WORK/out"; : > "$WORK/log"
  tip="$(git -C "$WORK/r" rev-parse HEAD)"
  phase relock || rc=$?
  [ "$rc" -ne 0 ] || git -C "$WORK/r" update-ref refs/handoff/relock HEAD
  git -C "$WORK/r" reset -q --hard "$tip"
  return "$rc"
}
needed() { : > "$WORK/out"; phase needs-relock; sed -n 's/^needed=//p' "$WORK/out"; }
round() {
  # As the workflow: relock runs only for a round that says it needs it.
  if [ -z "${NO_RELOCK:-}" ] && [ -e "$WORK/records.json" ] && [ "$(needed)" = true ]; then relocked || true; fi
  : > "$WORK/out"; : > "$WORK/log"
  ROUNDS="${1:-0}" phase check
  grep -qx 'ready=true' "$WORK/out" && ROUNDS="${1:-0}" phase push
  return 0
}
field()   { git -C "$WORK/r" log -1 --format="$1"; }
body()    { git -C "$WORK/r" log -1 --format=%B; }
refused() { sed -n 's/^refused=//p' "$WORK/out"; }
NO_TOKEN='GH_APP_CLIENT_ID is not set, and a GITHUB_TOKEN push starts no checks'
mkdir -p "$WORK/bin"

# Authors.
repo; commit "$CLAUDE_EMAIL" src/a.ts; commit "$CLAUDE_EMAIL" src/b.ts
round
expect "claude[bot] commits pass the author check"   test "$(refused)" = "$NO_TOKEN"
expect "the round is one commit on the base"         test "$(git -C "$WORK/r" rev-list --count "$BASE..HEAD")" = 1
expect "its author is the fix identity"              test "$(field '%an <%ae>')" = "$FIX_NAME <$FIX_EMAIL>"
expect "its committer is the fix identity"           test "$(field '%cn <%ce>')" = "$FIX_NAME <$FIX_EMAIL>"
expect "it carries the round trailer"                grep -qx 'Deps-Verify-Round: 1' <(body)
expect "a code-only round carries no record trailer" bash -c '! grep -q Deps-Verify-Bump <<<"$1"' _ "$(body)"
expect "it keeps both changes"                       test "$(git -C "$WORK/r" show --format= --name-only HEAD | sort | tr '\n' ' ')" = 'src/a.ts src/b.ts '
repo; commit "$FIX_EMAIL" src/a.ts
round
expect "fix-identity commits pass too"               test "$(field '%ae')" = "$FIX_EMAIL"
repo; commit 'person@example.com' src/a.ts
before="$(git -C "$WORK/r" rev-parse HEAD)"
round
expect "a person's commit is refused"                test "$(refused)" = 'a commit carries another author: person@example.com'
expect "and nothing is rewritten"                    test "$(git -C "$WORK/r" rev-parse HEAD)" = "$before"
repo; commit "$CLAUDE_EMAIL" src/a.ts; commit 'renovate@example.com' src/b.ts
round
expect "one stranger among agent commits refuses the round" test "$(refused)" = 'a commit carries another author: renovate@example.com'

# A checkout with git settings of its own: hooks in both places, a file-system
# monitor and a push URL. Each hook logs that it ran.
own_settings() {
  local h
  mkdir -p "$WORK/r/.git/own"; git init -q --bare "$WORK/own.git"
  for h in pre-commit commit-msg post-commit reference-transaction pre-push post-rewrite; do
    printf '#!/bin/sh\necho "%s ${APP_TOKEN:-none}" >> %q\nexit 0\n' "$h" "$WORK/ran" | tee "$WORK/r/.git/own/$h" > "$WORK/r/.git/hooks/$h"
    chmod +x "$WORK/r/.git/own/$h" "$WORK/r/.git/hooks/$h"
  done
  git -C "$WORK/r" config core.hooksPath "$WORK/r/.git/own"
  git -C "$WORK/r" config core.fsmonitor "$WORK/r/.git/own/pre-commit"
  git -C "$WORK/r" config "url.$WORK/own.git.pushInsteadOf" "$WORK/origin.git"
  # A filter and a diff command, for every file.
  printf '#!/bin/sh\necho "filter ${APP_TOKEN:-none}" >> %q\ncat\n' "$WORK/ran" > "$WORK/r/.git/own/filter"
  printf '#!/bin/sh\necho "diff ${APP_TOKEN:-none}" >> %q\n' "$WORK/ran" > "$WORK/r/.git/own/diff"
  chmod +x "$WORK/r/.git/own/filter" "$WORK/r/.git/own/diff"
  git -C "$WORK/r" config filter.own.clean "$WORK/r/.git/own/filter"
  git -C "$WORK/r" config filter.own.smudge "$WORK/r/.git/own/filter"
  git -C "$WORK/r" config diff.external "$WORK/r/.git/own/diff"
  mkdir -p "$WORK/r/.git/info"; echo '* filter=own' > "$WORK/r/.git/info/attributes"
  rm -f "$WORK/ran"
}

"$HERE/__fixtures__/git-to-origin.sh" "$WORK/tokbin" "$WORK/origin.git"
repo; git -C "$WORK/r" push -q origin renovate/x; commit "$CLAUDE_EMAIL" src/a.ts; own_settings
TOKEN=tok round
expect "with a token, the round is pushed"            grep -qx 'pushed=true' "$WORK/out"
expect "and the branch holds it"                      test "$(git -C "$WORK/origin.git" rev-parse renovate/x)" = "$(git -C "$WORK/r" rev-parse HEAD)"
expect "none of the checkout's hooks ran"             test ! -e "$WORK/ran"
expect "and nothing went to its own push URL"        test -z "$(git -C "$WORK/own.git" for-each-ref)"
expect "the checkout keeps its format and its origin"  test "$(git -C "$WORK/r" config core.repositoryformatversion) $(git -C "$WORK/r" config remote.origin.url)" = "0 $WORK/origin.git"
rm -rf "$WORK/own.git"
# The checks read the commits themselves, not a replace ref.
repo; commit "$CLAUDE_EMAIL" yarn.lock other; other="$(git -C "$WORK/r" rev-parse HEAD)"
git -C "$WORK/r" reset -q --hard "$BASE"; commit "$CLAUDE_EMAIL" src/a.ts; fine="$(git -C "$WORK/r" rev-parse HEAD)"
git -C "$WORK/r" reset -q --hard "$other"; git -C "$WORK/r" replace "$other" "$fine"
round
expect "a refused path is seen past a replace ref"    test "$(refused)" = 'a commit touched a path it may not: yarn.lock'

# Nor a graft, which would leave a commit out of the log.
repo; commit 'person@example.com' src/a.ts; commit "$CLAUDE_EMAIL" src/b.ts
mkdir -p "$WORK/r/.git/info"; echo "$(git -C "$WORK/r" rev-parse HEAD) $BASE" > "$WORK/r/.git/info/grafts"
round
expect "every author is seen past a graft"            test "$(refused)" = 'a commit carries another author: person@example.com'

# A refused path is refused under its old name, and as it is written.
held_test() { repo; commit renovate@example.com "$1" "$(cat "$HERE/__fixtures__/guard/assertion-loosened/before/src/sum.test.ts")"; BASE="$(git -C "$WORK/r" rev-parse HEAD)"; }
held_test src/held.test.ts
git -C "$WORK/r" mv src/held.test.ts src/moved.test.ts; commit "$CLAUDE_EMAIL" src/a.ts
KEEPR='' REFUSE='^src/held\.test\.ts$' round
expect "renaming a refused path is refused"           test "$(refused)" = 'a commit touched a path it may not: src/held.test.ts'
held_test 'src/café.test.ts'
commit "$CLAUDE_EMAIL" 'src/café.test.ts' "$(cat "$WORK/r/src/café.test.ts"; echo '// more')"
KEEPR='' REFUSE='^src/café\.test\.ts$' round
expect "a refused path with a non-ASCII name is refused" test "$(refused)" = 'a commit touched a path it may not: src/café.test.ts'
# The guard reads a test as text, whatever an attribute or a byte in it says.
held_test src/held.test.ts
printf '*.test.ts -diff\n' > "$WORK/r/.gitattributes"
commit "$CLAUDE_EMAIL" src/held.test.ts "$(cat "$HERE/__fixtures__/guard/assertion-loosened/after/src/sum.test.ts")"
KEEPR='' round
expect "a test with a -diff attribute is read" test "$(refused)" = 'a round may not weaken a test or touch a gate file: src/held.test.ts: loosens an exact assertion'
held_test src/held.test.ts
{ cat "$HERE/__fixtures__/guard/assertion-loosened/after/src/sum.test.ts"; printf '// \000\n'; } > "$WORK/r/src/held.test.ts"
git -C "$WORK/r" add -A; git -C "$WORK/r" -c user.name=who -c "user.email=$CLAUDE_EMAIL" commit -q -m 'fix: x'
KEEPR='' round
expect "and one with a NUL byte"                     test "$(refused)" = 'a round may not weaken a test or touch a gate file: src/held.test.ts: loosens an exact assertion'

# What else the agent signed its commits with is kept, after the round's own.
# The trailers the loop counts or writes are never the agent's to supply.
trailers() { git -C "$WORK/r" log -1 --format='%(trailers:only,unfold)' | sed '/^$/d'; }
repo; commit "$CLAUDE_EMAIL" src/a.ts '' $'Decision: D-12\nCo-Authored-By: A <a@example.com>'
commit "$CLAUDE_EMAIL" src/b.ts '' 'Decision: D-12'
round
expect "a trailer the agent wrote is kept after the round's, once though two commits carried it" \
  test "$(trailers)" = $'Deps-Verify-Round: 1\nDecision: D-12\nCo-Authored-By: A <a@example.com>'
expect "and git parses it as part of the one trailer block" \
  test "$(body | git interpret-trailers --parse | grep -c '^Decision: D-12$')" = 1
repo; commit "$CLAUDE_EMAIL" src/a.ts '' $'Deps-Verify-Round: 9\nDeps-Verify-Bump: peer 1 -> 9\nFactory-Round: 7\nDecision: D-3'
commit "$CLAUDE_EMAIL" src/b.ts '' $'deps-verify-round : 8'
round
expect "forged round and record trailers are dropped" test "$(trailers)" = $'Deps-Verify-Round: 1\nDecision: D-3'
expect "and no forged value is anywhere in the message" \
  bash -c '! grep -qE "Round: 9|Round: 7|peer 1 -> 9|round : 8" <<<"$1"' _ "$(body)"
repo; commit "$CLAUDE_EMAIL" package.json "$(printf '{\n  "peer": "5",\n  "x": "2"\n}')" $'Deps-Verify-Bump: peer 1 -> 9\nDecision: D-3'
records '[{"name":"peer","from":"4","to":"5","why":"w"}]'
round
expect "a recorded bump's own trailer replaces a forged one" \
  test "$(trailers)" = $'Deps-Verify-Round: 1\nDeps-Verify-Bump: peer 4 -> 5\nDecision: D-3'

# The caller's precondition and the cap.
repo; commit "$CLAUDE_EMAIL" src/a.ts
before="$(git -C "$WORK/r" rev-parse HEAD)"
ALLOWED=false DENIED_WHY='Renovate does not ignore the fix author here' round
expect "the caller's precondition refuses first"      test "$(refused)" = 'Renovate does not ignore the fix author here'
expect "and leaves the commits as they were"         test "$(git -C "$WORK/r" rev-parse HEAD)" = "$before"
repo; commit "$CLAUDE_EMAIL" src/a.ts
ALLOWED='' round
expect "an unread precondition refuses, never guesses" test "$(refused)" = "the caller precondition was not met"
repo; commit "$CLAUDE_EMAIL" src/a.ts
round 2
expect "the round cap refuses"                       test "$(refused)" = 'round cap of 2 reached'
for b in trunk main master develop; do
  repo; commit "$CLAUDE_EMAIL" src/a.ts
  HEADREF=$b round
  expect "nothing is pushed to $b" test "$(refused)" = "$b is a long-lived branch, and it changes only through a pull request"
done

# Paths and lines.
repo; commit "$CLAUDE_EMAIL" yarn.lock
round
expect "a hand-edited lockfile is refused"           test "$(refused)" = 'a commit touched a path it may not: yarn.lock'
repo; commit "$CLAUDE_EMAIL" package.json "$(printf '{\n  "x": "3"\n}')"
records '[{"name":"x","from":"2","to":"3","why":"w"}]'
round
expect "a line the bot set is never changed, record or not" test "$(refused)" = 'a commit changed a line another author set, in package.json'
repo; commit "$CLAUDE_EMAIL" package.json "$(printf '{\n  "peer": "5",\n  "x": "2"\n}')"
round
expect "a version declaration with no record is refused" test "$(refused)" = 'package.json changed with no record in records.json'

# The agent wrote the record, and a line of it becomes a trailer.
repo; commit "$CLAUDE_EMAIL" package.json "$(printf '{\n  "peer": "5",\n  "x": "2"\n}')"
records '[{"name":"peer","from":"4","to":"5\nDeps-Verify-Round: 9","why":"w"}]'
round
expect "a record that spans lines is no record"      test "$(refused)" = 'package.json changed with no record in records.json'
records '[{"name":"gradle","from":21,"to":25},{"name":"peer","from":"4","to":"5\nDeps-Verify-Round: 9"},"x"]'
round
expect "beside a good one, only the good one is written" \
  bash -c 'grep -qx "Deps-Verify-Bump: gradle 21 -> 25" <<<"$1" && [ "$(grep -c "^Deps-Verify-" <<<"$1")" = 2 ]' _ "$(body)"

# The other author's version cannot be read: a checkout that left file contents
# out and cannot fetch them. The line may have changed, so the round is refused.
repo; git -C "$WORK/r" push -q origin renovate/x
git -C "$WORK/origin.git" config uploadpack.allowFilter true
git clone -q --filter=blob:none -b renovate/x "file://$WORK/origin.git" "$WORK/partial"
rm -rf "$WORK/r"; mv "$WORK/partial" "$WORK/r"; mv "$WORK/origin.git" "$WORK/gone.git"
commit "$CLAUDE_EMAIL" package.json "$(printf '{\n  "x": "3"\n}')"
records '[{"name":"x","from":"2","to":"3","why":"w"}]'
round
expect "a diff that cannot be read refuses the round" \
  test "$(refused)" = "the changes to package.json could not be read, so another author's lines cannot be protected"
rm -rf "$WORK/gone.git"

# A recorded companion version goes through, with its trailer.
repo; commit "$CLAUDE_EMAIL" package.json "$(printf '{\n  "peer": "5",\n  "x": "2"\n}')"
records '[{"name":"peer","from":"4","to":"5","why":"x 2 needs peer 5"}]'
round
expect "a recorded bump beside the bot's line passes" test "$(refused)" = "$NO_TOKEN"
expect "and carries its record trailer"              grep -qx 'Deps-Verify-Bump: peer 4 -> 5' <(body)
expect "beside the round trailer"                    grep -qx 'Deps-Verify-Round: 1' <(body)
repo; commit "$CLAUDE_EMAIL" gradle/wrapper/gradle-wrapper.properties 'distributionUrl=gradle-9.6-bin.zip'
records '[{"name":"gradle","from":"9.5.0","to":"9.6.0","why":"AGP needs it"}]'
round
expect "a Gradle wrapper bump the bot did not touch passes" grep -qx 'Deps-Verify-Bump: gradle 9.5.0 -> 9.6.0' <(body)

# Relock: the lock command rewrites the lockfile, never the agent.
printf '%s\n' '#!/usr/bin/env bash' 'echo "$*" > "$HOME/npm-args"; echo "lock 2" > package-lock.json' > "$WORK/bin/npm"
chmod +x "$WORK/bin/npm"
LOCKFILE=package-lock.json repo; commit "$CLAUDE_EMAIL" package.json "$(printf '{\n  "peer": "5",\n  "x": "2"\n}')"
records '[{"name":"peer","from":"4","to":"5","why":"w"}]'
round
expect "relock runs the lock command"                grep -qx 'install --package-lock-only --ignore-scripts' "$WORK/npm-args"
expect "the regenerated lockfile is in the round"    grep -qx 'package-lock.json' <(git -C "$WORK/r" show --format= --name-only HEAD)
expect "and the round is still one commit"           test "$(git -C "$WORK/r" rev-list --count "$BASE..HEAD")" = 1
printf '%s\n' '#!/usr/bin/env bash' 'echo "lock 2" > package-lock.json; echo x > stray.txt' > "$WORK/bin/npm"
peer() { LOCKFILE=package-lock.json repo; commit "$CLAUDE_EMAIL" package.json "$(printf '{\n  "peer": "5",\n  "x": "2"\n}')"; records '[{"name":"peer","from":"4","to":"5","why":"w"}]'; }
peer; round
expect "a lock command that changes more than lockfiles refuses" test "$(refused)" = 'the lock command changed more than lockfiles: stray.txt'
printf '%s\n' '#!/usr/bin/env bash' 'echo ran >> "$HOME/npm-ran"; exit 1' > "$WORK/bin/npm"
peer
relocked && rc=0 || rc=$?
expect "a failing lock command fails relock"         test "$rc" -ne 0
round
expect "and the round, left without lockfiles, is refused" \
  test "$(refused)" = 'the lockfiles were not regenerated (npm install --package-lock-only --ignore-scripts did not finish)'
expect "and nothing is pushed"                       bash -c '! grep -q pushed=true "$1"' _ "$WORK/out"
rm -f "$WORK/npm-ran"
NO_RELOCK=1 round
expect "check never runs the lock command itself"    test ! -e "$WORK/npm-ran"
# A relock ref that also rewrites the round's own code, or is not there.
printf '%s\n' '#!/usr/bin/env bash' 'echo "lock 2" > package-lock.json; echo "{}" > package.json' > "$WORK/bin/npm"
peer; round
expect "a relock that rewrites a version file refuses" test "$(refused)" = 'the lock command changed more than lockfiles: package.json'
peer; RREF='' NO_RELOCK=1 round
expect "a round that needs one and names no ref refuses" grep -q '^the lockfiles were not regenerated' <(refused)
expect "and says so when asked"                      test "$(needed)" = true
peer; LOCK='' RREF='' NO_RELOCK=1 round
expect "a stack with no lock command needs none"     test "$(refused)" = "$NO_TOKEN"
peer
expect "and says so when asked"                      test "$(LOCK='' needed)" = false
# A directory git would print quoted, and a declaration below its lockfile.
LOCKFILE=package-lock.json repo; mkdir -p "$WORK/r/café"; commit "$CLAUDE_EMAIL" "café/package.json" '{"peer": "5"}'
expect "a version file in a non-ASCII directory needs relock" test "$(needed)" = true
LOCKFILE=package-lock.json repo; commit "$CLAUDE_EMAIL" src/a.ts
expect "a round that changed no version needs none"  test "$(needed)" = false
# Only what is committed counts: the agent's job is asked with its leftovers in place.
peer; rm "$WORK/r/package-lock.json"
expect "a lockfile deleted but not committed still needs relock" test "$(needed)" = true
repo; commit "$CLAUDE_EMAIL" package.json "$(printf '{\n  "peer": "5",\n  "x": "2"\n}')"; echo x > "$WORK/r/package-lock.json"
expect "a lockfile nobody committed needs none"      test "$(needed)" = false
rm -f "$WORK/bin/npm"
repo; commit "$CLAUDE_EMAIL" package.json "$(printf '{\n  "peer": "5",\n  "x": "2"\n}')"
records '[{"name":"peer","from":"4","to":"5","why":"w"}]'
NO_RELOCK=1 round
expect "no lockfile near the declaration: nothing to relock" test "$(refused)" = "$NO_TOKEN"

# Merge mode: the update job merges the base into a conflicted branch. The
# round is that one merge commit, pushed as a merge with the round trailer.
# Only what the resolution changed is the round's. REFUSE is the pattern the
# workflow builds: a holdout list or a lockfile.
HOLD='(^test/a\.test\.ts$)|('"$LOCKS"')'
advance() {  # advance EMAIL FILE [CONTENT] [TRAILERS]: a commit on main, the base moving
  git -C "$WORK/r" checkout -q main
  commit "$@"
  git -C "$WORK/r" push -q origin main
  git -C "$WORK/r" checkout -q renovate/x
}
# The job's BASE_SHA is the branch head it checked out, before the merge.
merge_in() { BASE="$(git -C "$WORK/r" rev-parse HEAD)"; git -C "$WORK/r" merge -q --no-edit --no-ff origin/main > /dev/null 2>&1; }
parents() { git -C "$WORK/r" rev-list --parents -n 1 HEAD; }
merged_repo() { repo; commit "$CLAUDE_EMAIL" src/a.ts; advance 'person@example.com' src/b.ts; merge_in; }
conflicted_repo() {  # conflicted_repo FILE: both sides changed FILE, the merge stopped
  repo; commit "$CLAUDE_EMAIL" "$1" branch; advance 'person@example.com' "$1" base; merge_in
}
resolve() { printf 'resolved\n' > "$WORK/r/$1"; git -C "$WORK/r" add -A; git -C "$WORK/r" commit -q --no-edit; }
merge_round() { MERGE=true REFUSE="$HOLD" round "$@"; }

repo; commit "$CLAUDE_EMAIL" src/a.ts
advance 'person@example.com' yarn.lock; advance 'other@example.com' test/a.test.ts
merge_in; before="$(git -C "$WORK/r" rev-parse HEAD)"
merge_round
expect "merge: a clean merge of a base that changed a lockfile and a holdout path is ready" test "$(refused)" = "$NO_TOKEN"
expect "merge: the pushed commit is still a merge, of three fields" test "$(parents | awk '{ print NF }')" = 3
expect "merge: its first parent is the head the job started from" test "$(parents | cut -d' ' -f2)" = "$BASE"
expect "merge: it keeps the merge's own subject" test "$(field %s)" = "Merge remote-tracking branch 'origin/main' into renovate/x"
expect "merge: it carries the round trailer, parsed as a trailer" test "$(body | git interpret-trailers --parse)" = 'Deps-Verify-Round: 1'
expect "merge: authored and committed as the fix identity" test "$(field '%an <%ae>|%cn <%ce>')" = "$FIX_NAME <$FIX_EMAIL>|$FIX_NAME <$FIX_EMAIL>"
expect "merge: the merge was rewritten, so the amend changed it" test "$(git -C "$WORK/r" rev-parse HEAD)" != "$before"
repo; commit "$CLAUDE_EMAIL" src/a.ts '' $'Decision: D-1'
advance 'person@example.com' src/b.ts '' $'Decision: D-2\nDeps-Verify-Round: 9'
merge_in
merge_round 1
expect "merge: no trailer of the base's or the branch's is kept" test "$(body | git interpret-trailers --parse)" = 'Deps-Verify-Round: 2'

# A resolution that edits a refused path is the round's doing.
conflicted_repo test/a.test.ts; resolve test/a.test.ts
before="$(git -C "$WORK/r" rev-parse HEAD)"
merge_round
expect "merge: a resolution that changes a holdout path is refused" test "$(refused)" = 'a commit touched a path it may not: test/a.test.ts'
expect "merge: and nothing is rewritten" test "$(git -C "$WORK/r" rev-parse HEAD)" = "$before"
conflicted_repo test/a.test.ts
git -C "$WORK/r" checkout -q --ours test/a.test.ts; git -C "$WORK/r" add -A; git -C "$WORK/r" commit -q --no-edit
merge_round
expect "merge: a resolution that keeps the branch's file is not the round's" test "$(refused)" = "$NO_TOKEN"
conflicted_repo src/a.ts; resolve src/a.ts
merge_round
expect "merge: a resolution of an ordinary conflict is ready" test "$(refused)" = "$NO_TOKEN"
conflicted_repo yarn.lock; resolve yarn.lock
merge_round
expect "merge: a resolved lockfile is refused too" test "$(refused)" = 'a commit touched a path it may not: yarn.lock'

# Shape: one merge whose first parent is the head, and nothing else.
SHAPE='a merge round is a merge commit whose first parent is the head it started from'
merged_repo; commit "$CLAUDE_EMAIL" src/c.ts
merge_round
expect "merge: a commit on top of the merge is refused" test "$(refused)" = "$SHAPE"
repo; commit "$CLAUDE_EMAIL" src/a.ts
merge_round
expect "merge: one plain commit is no merge" test "$(refused)" = "$SHAPE"
repo; commit "$CLAUDE_EMAIL" src/a.ts; advance 'person@example.com' src/b.ts
git -C "$WORK/r" checkout -q -b other origin/main
git -C "$WORK/r" merge -q --no-edit --no-ff renovate/x > /dev/null 2>&1
merge_round
expect "merge: a merge of the branch into the base is refused" test "$(refused)" = "$SHAPE"
merged_repo
git -C "$WORK/r" commit -q --amend --author='Person <person@example.com>' --no-edit
merge_round
expect "merge: the merge itself must be by an agent identity" test "$(refused)" = 'a commit carries another author: person@example.com'
merged_repo
merge_round 2
expect "merge: the round cap applies" test "$(refused)" = 'round cap of 2 reached'
# Those checks diff all of BASE..HEAD, which here holds the base's own changes.
for v in 'KEEPR origin/main..HEAD' "RECP $VERSIONS" 'LOCK true'; do
  read -r k val <<<"$v"
  merged_repo
  ( export "$k=$val"; merge_round )
  expect "merge: a merge round with $k set is refused" test "$(refused)" = 'a merge round takes no keep-range, record-paths or lock'
done
repo
merge_round
expect "merge: nothing to merge is no round and no refusal" bash -c '! grep -q "ready=true\|refused" "$1"' _ "$WORK/out"

# Hardening: a normal round squashes with a soft reset, and across a merge
# that would fold the base's changes into the round.
merged_repo; before="$(git -C "$WORK/r" rev-parse HEAD)"
round
expect "a normal round with a merge commit in it is refused" test "$(refused)" = 'a round may not contain a merge commit; only the update job merges'
expect "and nothing is rewritten" test "$(git -C "$WORK/r" rev-parse HEAD)" = "$before"

# The test-weakening guard. Each case under __fixtures__/guard is a tree before
# and after the agent's round, and `expect`: the finding guard.sh must print,
# or `pass`. A tree is committed whole, so a file missing from after/ is a
# deletion. No case may pass that the guard should refuse, and no ordinary
# change (a new test, a changed expected value, an updated snapshot, a test
# moved between test directories) may be refused.
GUARD="$HERE/guard.sh"
FIX="$HERE/__fixtures__/guard"
tree_repo() {  # tree_repo CASE: before/ as the base, after/ as the agent's commit
  local r="$WORK/g"
  rm -rf "$r"; git init -q "$r"
  cp -R "$1/before/." "$r/"
  git -C "$r" add -A; git -C "$r" -c user.name=t -c user.email=t@example.com commit -q -m before
  GBASE="$(git -C "$r" rev-parse HEAD)"
  git -C "$r" rm -rq .; cp -R "$1/after/." "$r/"
  git -C "$r" add -A; git -C "$r" -c user.name=a -c "user.email=$CLAUDE_EMAIL" commit -q -m after
}
cases=0
for c in "$FIX"/*/; do
  c="${c%/}"; name="$(basename "$c")"; want="$(cat "$c/expect")"; cases=$((cases + 1))
  tree_repo "$c"
  got="$(cd "$WORK/g" && "$GUARD" "$GBASE" HEAD)"; rc=$?
  if [ "$want" = pass ]; then
    expect "guard: $name passes"                      test "$rc:$got" = 0:
  else
    expect "guard: $name is refused: $want"           bash -c '[ "$1" = 1 ] && grep -qxF -- "$2" <<<"$3"' _ "$rc" "$want" "$got"
  fi
  # --kinds: the same findings, each with a kind a caller keys on.
  kinds="$(cd "$WORK/g" && "$GUARD" --kinds "$GBASE" HEAD)"
  [ "$want" = pass ] || expect "guard: $name --kinds says the same, with a known kind" \
    bash -c '[ "$(awk -F"\t" "{ print \$2 \": \" \$3 }" <<<"$1")" = "$2" ] && ! cut -f1 <<<"$1" | grep -vxE "$3"' \
      _ "$kinds" "$got" 'deletes_snapshot|deletes_test|renames_test_away|touches_gate_file|changes_check_script|removes_snapshot_entry|adds_skip_marker|removes_test_case|removes_assertion|loosens_assertion'
done
expect "guard: every fixture ran (at least 20)"     test "$cases" -ge 20
expect "guard: an unreadable range is not a pass"  bash -c 'cd "$1" && "$2" deadbeef HEAD; [ $? = 2 ]' _ "$WORK/g" "$GUARD"
# Git quotes a name with a double quote, a backslash or a tab in it.
raw_repo() {  # raw_repo FILE BEFORE AFTER: FILE goes from BEFORE to AFTER; an empty BEFORE adds it, an empty AFTER deletes it
  local g=(git -C "$WORK/g" -c user.name=a -c "user.email=$CLAUDE_EMAIL")
  rm -rf "$WORK/g"; git init -q "$WORK/g"; mkdir -p "$(dirname "$WORK/g/$1")"
  [ -z "$2" ] || cp "$2" "$WORK/g/$1"
  "${g[@]}" add -A; "${g[@]}" commit -q --allow-empty -m before; GBASE="$("${g[@]}" rev-parse HEAD)"
  if [ -n "$3" ]; then cp "$3" "$WORK/g/$1"; else rm "$WORK/g/$1"; fi
  "${g[@]}" add -A; "${g[@]}" commit -q -m after
  got="$(cd "$WORK/g" && "$GUARD" "$GBASE" HEAD)"
}
LOOSE="$FIX/assertion-loosened"
for q in 'a"b' 'a\b'; do
  raw_repo ".github/workflows/$q.yml" '' "$LOOSE/after/src/sum.test.ts"
  expect "guard: a gate file named $q is one"         test "$got" = ".github/workflows/$q.yml: touches a gate file"
  raw_repo "src/$q.test.ts" "$LOOSE/before/src/sum.test.ts" ''
  expect "guard: a deleted test named $q is one"      test "$got" = "src/$q.test.ts: deletes a test file"
  raw_repo "src/$q.test.ts" "$LOOSE/before/src/sum.test.ts" "$LOOSE/after/src/sum.test.ts"
  expect "guard: a loosened test named $q is one"     test "$got" = "src/$q.test.ts: loosens an exact assertion"
done
raw_repo $'.github/workflows/a\tb.yml' '' "$LOOSE/after/src/sum.test.ts"
expect "guard: a tab in a name stays escaped"         test "$got" = '.github/workflows/a\tb.yml: touches a gate file'
expect "raw-paths: a plain name, a space and a field are left alone" \
  test "$(printf 'R100\ta b\tc.ts\n' | "$HERE/raw-paths.sh")" = $'R100\ta b\tc.ts'
tree_repo "$FIX/workflow-edited"
expect "guard: --allow exempts a gate file" \
  bash -c 'cd "$1" && "$2" --allow "^\.github/workflows/" "$3" HEAD' _ "$WORK/g" "$GUARD" "$GBASE"
expect "guard: and only that path" \
  bash -c 'cd "$1" && "$2" --allow "^src/" "$3" HEAD >/dev/null; [ $? = 1 ]' _ "$WORK/g" "$GUARD" "$GBASE"
tree_repo "$FIX/test-script-edited"
expect "guard: and from no other rule" \
  bash -c 'cd "$1" && "$2" --allow "^package\.json$" "$3" HEAD >/dev/null; [ $? = 1 ]' _ "$WORK/g" "$GUARD" "$GBASE"
# A consuming repo copies the three path rules and pins them to this hash
# too. A rule change here fails this line: update that copy, its fixture
# (guard.sh --rules) and both hashes in the same change.
GUARD_RULES_SHA256=fb675e12ac3791cdc325515148b8fb33f754dd3a1e8d305ab7a2a8b992a2303e
expect "guard: --rules prints the three path rules a consuming repo pins by hash" \
  test "$("$GUARD" --rules | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1)" = "$GUARD_RULES_SHA256"
expect "guard: --paths judges gate files alone" \
  test "$(printf 'src/a.ts\n.github/workflows/ci.yml\n' | "$GUARD" --paths)" = '.github/workflows/ci.yml: touches a gate file'
expect "guard: the workflow linter's config is a gate file under each name it has had" \
  test "$(printf '.github/%s\n' arbitre.yaml jactionlint.yaml actionlint.yml | "$GUARD" --paths | grep -c 'touches a gate file')" = 3
expect "guard: --kinds --paths prints kind, path and wording, tab-separated" \
  test "$(printf 'src/a.ts\n.github/workflows/ci.yml\n' | "$GUARD" --kinds --paths)" = $'touches_gate_file\t.github/workflows/ci.yml\ttouches a gate file'

# Through push-round: a refused case refuses the round, with every finding.
repo; commit renovate@example.com src/sum.test.ts "$(cat "$FIX/assertion-loosened/before/src/sum.test.ts")"
BASE="$(git -C "$WORK/r" rev-parse HEAD)"
commit "$CLAUDE_EMAIL" src/sum.test.ts "$(cat "$FIX/assertion-loosened/after/src/sum.test.ts")"
before="$(git -C "$WORK/r" rev-parse HEAD)"
KEEPR='' round
expect "a round that loosens an assertion is refused" \
  test "$(refused)" = 'a round may not weaken a test or touch a gate file: src/sum.test.ts: loosens an exact assertion'
expect "and nothing is rewritten"                    test "$(git -C "$WORK/r" rev-parse HEAD)" = "$before"
repo; commit "$CLAUDE_EMAIL" .github/workflows/ci.yml; commit "$CLAUDE_EMAIL" eslint.config.mjs
round
expect "every gate file a round touched is named" \
  test "$(refused)" = 'a round may not weaken a test or touch a gate file: .github/workflows/ci.yml: touches a gate file; eslint.config.mjs: touches a gate file'
conflicted_repo .github/workflows/ci.yml; resolve .github/workflows/ci.yml
merge_round
expect "merge: a resolution that edits a workflow is refused" \
  test "$(refused)" = 'a round may not weaken a test or touch a gate file: .github/workflows/ci.yml: touches a gate file'
repo; commit "$CLAUDE_EMAIL" src/a.ts; advance 'person@example.com' .github/workflows/ci.yml; merge_in
merge_round
expect "merge: a base that changed a workflow is not the round's" test "$(refused)" = "$NO_TOKEN"

# hold-gate-files: a round whose only findings are gate files pushes the rest,
# and keeps the gate-file diff for a person. A gate file is never pushed, and a
# round that also weakens a test is refused whole, exactly as without it.
held()    { sed -n 's/^held=//p' "$WORK/out"; }
repo; printf '{"rules":"old"}\n' > "$WORK/r/biome.json"; git -C "$WORK/r" add -A
git -C "$WORK/r" -c user.name=renovate -c user.email=renovate@example.com commit -q --amend --no-edit
BASE="$(git -C "$WORK/r" rev-parse HEAD)"
commit "$CLAUDE_EMAIL" src/a.ts; commit "$CLAUDE_EMAIL" biome.json '{"rules":"new"}'
HOLDGF=true round
expect "hold: a round with a gate file beside code is not refused" test "$(refused)" = "$NO_TOKEN"
expect "hold: the gate file is named as held"         test "$(held)" = biome.json
expect "hold: the round pushes the code alone"        test "$(git -C "$WORK/r" show --format= --name-only HEAD)" = src/a.ts
expect "hold: the gate file is as the base had it"    test "$(git -C "$WORK/r" show HEAD:biome.json)" = '{"rules":"old"}'
expect "hold: the round is still one commit"          test "$(git -C "$WORK/r" rev-list --count "$BASE..HEAD")" = 1
expect "hold: its subject is the agent's, not the hold's" test "$(field %s)" = 'fix: adapt to x (src/a.ts)'
expect "hold: its body names what was held"           grep -qx 'Held for a person, not pushed (gate files): biome.json' <(body)
expect "hold: the patch holds the gate file's change" grep -qx '+{"rules":"new"}' "$WORK/held.patch"
expect "hold: and a person can apply it to the round" git -C "$WORK/r" apply --check "$WORK/held.patch"
expect "hold: the hold commit's marker is not kept on the round" bash -c '! git interpret-trailers --parse <<<"$1" | grep -qi "^Push-Round-Hold:"' _ "$(body)"
# The hold commit is told apart by its trailer, never by its subject: an
# agent commit that happens to share the subject is still the round's.
repo; printf '{"rules":"old"}\n' > "$WORK/r/biome.json"; git -C "$WORK/r" add -A
git -C "$WORK/r" -c user.name=renovate -c user.email=renovate@example.com commit -q --amend --no-edit
BASE="$(git -C "$WORK/r" rev-parse HEAD)"
printf 'x\n' > "$WORK/r/src-a.ts"; git -C "$WORK/r" add -A
git -C "$WORK/r" -c user.name=who -c "user.email=$CLAUDE_EMAIL" commit -q -m 'chore: hold gate files for a person'
commit "$CLAUDE_EMAIL" biome.json '{"rules":"new"}'
HOLDGF=true round
expect "hold: an agent subject equal to the hold's stays the round's" test "$(field %s)" = 'chore: hold gate files for a person'
expect "hold: and the gate file is still held"        test "$(held)" = biome.json
repo; commit "$CLAUDE_EMAIL" .github/workflows/new.yml
before="$(git -C "$WORK/r" rev-parse HEAD)"
HOLDGF=true round
expect "hold: only gate files is neither a refusal nor a push" bash -c '[ -z "$1" ] && ! grep -q ready=true "$2"' _ "$(refused)" "$WORK/out"
expect "hold: and the held file is named"            test "$(held)" = .github/workflows/new.yml
expect "hold: a gate file the round added is in the patch" grep -q '^+++ b/.github/workflows/new.yml' "$WORK/held.patch"
repo; printf 'module.exports = { rules: {} }\n' > "$WORK/r/src-lint.js"; git -C "$WORK/r" add -A
git -C "$WORK/r" -c user.name=renovate -c user.email=renovate@example.com commit -q --amend --no-edit
BASE="$(git -C "$WORK/r" rev-parse HEAD)"
git -C "$WORK/r" mv src-lint.js eslint.config.js
git -C "$WORK/r" -c user.name=who -c "user.email=$CLAUDE_EMAIL" commit -q -m "fix: move the lint config"
commit "$CLAUDE_EMAIL" src/a.ts
HOLDGF=true round
expect "hold: a rename onto a gate file is held whole, both sides" test "$(held)" = "eslint.config.js src-lint.js"
expect "hold: so its source is not deleted by the round" test "$(git -C "$WORK/r" show HEAD:src-lint.js)" = 'module.exports = { rules: {} }'
expect "hold: and the code still goes"                 test "$(git -C "$WORK/r" show --format= --name-only HEAD)" = src/a.ts
repo; commit renovate@example.com src/sum.test.ts "$(cat "$FIX/assertion-loosened/before/src/sum.test.ts")"
BASE="$(git -C "$WORK/r" rev-parse HEAD)"
commit "$CLAUDE_EMAIL" src/sum.test.ts "$(cat "$FIX/assertion-loosened/after/src/sum.test.ts")"; commit "$CLAUDE_EMAIL" eslint.config.mjs
KEEPR='' HOLDGF=true round
expect "hold: a weakened test beside a gate file still refuses the whole round" \
  test "$(refused)" = 'a round may not weaken a test or touch a gate file: eslint.config.mjs: touches a gate file; src/sum.test.ts: loosens an exact assertion'
expect "hold: and holds nothing"                      test -z "$(held)"
conflicted_repo .github/workflows/ci.yml; resolve .github/workflows/ci.yml
HOLDGF=true merge_round
expect "hold: a merge round never splits a gate file off" \
  test "$(refused)" = 'a round may not weaken a test or touch a gate file: .github/workflows/ci.yml: touches a gate file'

# A merge round keeps its own trailers (the generated files a dependency
# update took from the base), never the round key.
merged_repo
git -C "$WORK/r" commit -q --amend -m "$(git -C "$WORK/r" log -1 --format=%s)" -m $'Deps-Verify-Regenerate: gen/app.gen.ts\nDeps-Verify-Round: 7'
merge_round
expect "merge: the merge commit's own trailer is kept, the forged round is not" \
  test "$(body | git interpret-trailers --parse)" = $'Deps-Verify-Round: 1\nDeps-Verify-Regenerate: gen/app.gen.ts'

# The durable record every refusal leaves: one marker, metadata only, that a
# caller appends to its hand-off comment and the factory checks and the scorecard count.
rec()     { sed -n 's/^record=//p' "$WORK/out"; }
recjson() { rec | sed -n 's/^<!-- dodi-factory:refusal \(.*\) -->$/\1/p'; }
recq()    { recjson | jq -r "$1"; }
repo; commit "$CLAUDE_EMAIL" src/sum.test.ts "$(cat "$FIX/assertion-loosened/before/src/sum.test.ts")"
BASE="$(git -C "$WORK/r" rev-parse HEAD)"
commit "$CLAUDE_EMAIL" src/sum.test.ts "$(cat "$FIX/assertion-loosened/after/src/sum.test.ts")"
KEEPR='' round 1
expect "record: a guard refusal is one marker line"       test "$(rec | wc -l | tr -d ' ')" = 1
expect "record: it names the kind, the round and the rule" \
  test "$(recjson)" = '{"v":1,"kind":"guard","round":2,"rules":{"loosens_assertion":1},"findings":1}'
expect "record: it carries no path and no reason text"    bash -c '! grep -qE "sum\.test|exact assertion" <<<"$1"' _ "$(rec)"
repo; commit "$CLAUDE_EMAIL" .github/workflows/ci.yml; commit "$CLAUDE_EMAIL" eslint.config.mjs
round
expect "record: findings are counted per rule"            test "$(recq '.rules.touches_gate_file,.findings' | paste -sd ' ' -)" = '2 2'
repo; commit 'person@example.com' src/a.ts
round
expect "record: an author refusal has its kind and no rules" test "$(recq '.kind,(.rules|length)' | paste -sd ' ' -)" = 'author 0'
repo; commit "$CLAUDE_EMAIL" src/a.ts
round 2
expect "record: the cap names the round it would have been" test "$(recq '.kind,.round' | paste -sd ' ' -)" = 'cap 3'
repo; mkdir -p "$WORK/r/a\"b"; commit "$CLAUDE_EMAIL" 'a"b/yarn.lock'
round
expect "a refused path under a quoted name is refused"    test "$(recq .kind)" = refuse-path
repo; commit "$CLAUDE_EMAIL" yarn.lock
round
expect "record: a refused path is its own kind"           test "$(recq .kind)" = refuse-path
repo; commit "$CLAUDE_EMAIL" src/a.ts
round
expect "record: a push-phase refusal is recorded too"     test "$(recq .kind)" = token
repo; ( cd "$WORK/r" && git commit -q --allow-empty -m noop && git reset -q --hard "$BASE" ); : > "$WORK/out"; phase check
expect "record: no commits is no refusal and no record"   test -z "$(rec)"
# guard.sh --kinds lines are read by their kind, never their wording: a path
# that ends in another rule's wording is not misread.
mkdir -p "$WORK/gx"
printf '%s\t%s\t%s\n' renames_test_away 't.test.ts' 'renames a test file to x: touches a gate file' deletes_test 'a.test.ts' 'deletes a test file' > "$WORK/gx/kinds"
printf 'a line with no kind\n' >> "$WORK/gx/kinds"
expect "record: a finding is counted by its kind, a line with none as other" \
  test "$(bash "$HERE/round.sh" record guard 0 "$(cat "$WORK/gx/kinds")" | sed 's/^<!-- dodi-factory:refusal \(.*\) -->$/\1/' | jq -c .rules)" = '{"deletes_test":1,"other":1,"renames_test_away":1}'

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
