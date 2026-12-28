#!/usr/bin/env bash
# Assert what a hand-off carries from one checkout to another and what intake
# refuses, between two real clones of one origin. Every case works in a new
# directory of its own, so nothing is cleared between them.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/agent-handoff-test.XXXXXX")" || exit 1
trap 'rm -rf "${WORK:?}"' EXIT
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }
expect() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

REF=refs/handoff/round
save() { git -C "$1" add -A; git -C "$1" -c user.name="${3:-a}" -c user.email=a@example.com commit -q -m "$2"; }
# clones: a new case. A is the agent's checkout (contents on demand, as
# deps-verify's), P the publishing one, both detached at the PR's head, BASE.
# H is where the hand-off is packed and unpacked.
n=0
clones() {
  n=$((n + 1)); T="$WORK/$n"; mkdir "$T" "$T/agent-out"
  A="$T/agent" P="$T/publish" H="$T/handoff-round"
  git init -q --bare -b main "$T/o.git"
  git -C "$T/o.git" config uploadpack.allowFilter true
  git clone -q "$T/o.git" "$T/seed" 2>/dev/null
  echo 1 > "$T/seed/a"; save "$T/seed" init; git -C "$T/seed" push -q origin HEAD:main
  git -C "$T/seed" checkout -q -b pr; echo 2 > "$T/seed/a"; save "$T/seed" bump; git -C "$T/seed" push -q origin pr
  BASE="$(git -C "$T/seed" rev-parse HEAD)"
  git -C "$T/seed" checkout -q main; echo 3 > "$T/seed/b"; save "$T/seed" later; git -C "$T/seed" push -q origin main
  git clone -q --filter=blob:none --no-checkout "file://$T/o.git" "$A"; git -C "$A" checkout -q --detach "$BASE"
  git clone -q --no-checkout "$T/o.git" "$P"; git -C "$P" checkout -q --detach "$BASE"
}
FILES='verdict.json 20
notes.md 20'
# run COMMAND CHECKOUT-DIR FILES-DIR
run() {
  : > "$T/out"
  ( cd "$2" && env RUNNER_TEMP="$T" NAME=round BASE_SHA="$BASE" DIR="$3" FILES="$FILES" CHECKOUT="${CHECKOUT:-true}" \
      FILES_ONLY="${FILES_ONLY:-}" GITHUB_OUTPUT="$T/out" "$HERE/handoff.sh" "$1" ) >> "$T/log" 2>&1
}
pack()   { run pack "$A" "$T/agent-out"; }
intake() { run intake "$P" "$T/in"; }
got()     { sed -n "s/^$1=//p" "$T/out"; }
has_ref() { git -C "$P" rev-parse -q --verify "$REF" >/dev/null; }
refused() { [ "$(got refused)" = "$1" ] && [ "$(got commits)" = 0 ] && ! has_ref && [ "$(git -C "$P" rev-parse HEAD)" = "$BASE" ]; }
bundle() { mkdir -p "$H"; git -C "$A" bundle create -q "$H/commits.bundle" "$@"; }

echo "== commits and files arrive as they were =="
clones
echo x > "$A/x"; save "$A" 'fix: one' 'claude[bot]'; echo y > "$A/y"; save "$A" 'fix: two'
tip="$(git -C "$A" rev-parse HEAD)"
echo '{}' > "$T/agent-out/verdict.json"; echo secret > "$T/agent-out/other"
pack
expect "pack counts the commits"                 test "$(got commits)" = 2
expect "and hands on only the files it was told" test "$(cd "$H" && echo *)" = 'commits.bundle verdict.json'
intake
expect "intake takes the same commits"           test "$(git -C "$P" rev-parse "$REF")" = "$tip"
expect "counts them, and refuses nothing"        test "$(got commits)$(got refused)" = 2
expect "and says that a hand-off arrived"        test "$(got received)" = true
expect "keeps their authors"                     test "$(git -C "$P" log -1 --format=%an "$REF~1")" = 'claude[bot]'
expect "checks them out"                         test "$(git -C "$P" rev-parse HEAD)" = "$tip"
expect "and puts the files in place"             test "$(cat "$T/in/verdict.json")" = '{}'

clones; echo x > "$A/x"; save "$A" fix; pack
CHECKOUT=false intake
expect "without checkout the tree stays"         test "$(git -C "$P" rev-parse HEAD)" = "$BASE"
expect "and the ref is there"                    has_ref

echo "== nothing to hand on =="
clones; pack
expect "no commits, no bundle"                   test "$(got commits)" = 0 -a ! -e "$H/commits.bundle"
clones; mkdir "$T/in"; echo old > "$T/in/verdict.json"
intake
expect "no artifact is no commits and no refusal" test "$(got commits)|$(got refused)" = '0|'
expect "and is told apart as no hand-off"        test "$(got received)" = false
expect "and a file from before is gone"          test ! -e "$T/in/verdict.json"
clones; echo '{}' > "$T/agent-out/verdict.json"; pack; intake
expect "a file with no commits is a hand-off"    test "$(got received)|$(got commits)" = 'true|0'
clones; git -C "$P" update-ref "$REF" HEAD
intake
expect "so are an earlier run's commits"         test -z "$(git -C "$P" for-each-ref "$REF")"

echo "== a merge of the base still arrives, for push-round to refuse =="
clones; echo x > "$A/x"; save "$A" fix
git -C "$A" -c user.name=a -c user.email=a@example.com merge -q -m merge origin/main; tip="$(git -C "$A" rev-parse HEAD)"
mv "$T/o.git" "$T/gone.git"
pack; intake
expect "with the base's commits left out of the bundle" test "$(git -C "$P" rev-parse "$REF")" = "$tip"

echo "== files =="
clones; ln -s /etc/hosts "$T/agent-out/verdict.json"; pack
expect "pack drops a link"                       test ! -e "$H/verdict.json"
ln -s /etc/hosts "$H/verdict.json"; printf '%21s' x > "$H/notes.md"; echo x > "$H/extra"
intake
expect "intake drops a link, a long file and one it does not know" test -z "$(ls -A "$T/in")"

echo "== files alone =="
clones; echo x > "$A/x"; save "$A" fix; echo '{}' > "$T/agent-out/verdict.json"; echo no > "$T/agent-out/other"
mkdir "$T/bare"   # not a checkout
FILES_ONLY=true run pack "$T/bare" "$T/agent-out"
expect "pack needs no checkout, and hands on no commits" test "$(got commits)|$(cd "$H" && echo *)" = '0|verdict.json'
bundle HEAD --not "$BASE"
FILES_ONLY=true run intake "$T/bare" "$T/in"
expect "neither does intake, which reads no bundle" test "$(got received)|$(got commits)|$(cd "$T/in" && echo *)" = 'true|0|verdict.json'
ln -sf /etc/hosts "$H/verdict.json"
FILES_ONLY=true run intake "$T/bare" "$T/in"
expect "and still drops a link"                  test -z "$(ls -A "$T/in")"

echo "== bundles intake refuses =="
# fixed: a case whose agent made one commit, with REF on it.
fixed() { clones; echo x > "$A/x"; save "$A" fix; pack; }
fixed; echo junk > "$H/commits.bundle"; intake
expect "one that is not a bundle"                refused 'the commits could not be read'
: > "$H/commits.bundle"; intake
expect "the empty one a failed pack leaves"      refused 'the commits could not be read'
fixed; mv "$H/commits.bundle" "$T/real"; ln -s "$T/real" "$H/commits.bundle"; intake
expect "a link, even to a good one"              refused "the commits' bundle is not a regular file"
fixed; git -C "$A" update-ref refs/heads/other HEAD
bundle refs/heads/other --not "$BASE"; intake
expect "another ref"                             refused "the commits' bundle names another ref than $REF"
bundle "$REF" refs/heads/other --not "$BASE"; intake
expect "a second ref beside the right one"       refused "the commits' bundle names another ref than $REF"
bundle "$REF" --not "$BASE"; MAX_BUNDLE=10 intake
expect "one over the size limit"                 refused 'the commits are over 10 bytes'
fixed; echo y > "$A/y"; save "$A" more; git -C "$A" update-ref "$REF" HEAD
bundle "$REF" --not HEAD~1; intake
expect "one that needs a commit nobody pushed"   refused 'the commits do not fit this checkout, or one is malformed'
clones; git -C "$A" checkout -q --detach origin/main; echo z > "$A/z"; save "$A" elsewhere; git -C "$A" update-ref "$REF" HEAD
bundle "$REF" --not origin/main; intake
expect "commits that start somewhere else"       refused "the commits do not start from $BASE"
# A tree git would never write: it holds an entry named .git.
clones; blob="$(echo x | git -C "$A" hash-object -w --stdin)"
tree="$(python3 -c 'import sys; sys.stdout.buffer.write(b"100644 .git\0" + bytes.fromhex(sys.argv[1]))' "$blob" \
  | git -C "$A" hash-object -t tree -w --stdin --literally)"
git -C "$A" update-ref "$REF" "$(git -C "$A" -c user.name=a -c user.email=a@example.com commit-tree -p "$BASE" -m bad "$tree")"
bundle "$REF" --not "$BASE"; intake
expect "a malformed tree"                        refused 'the commits do not fit this checkout, or one is malformed'

echo "== names =="
( cd "$P" && NAME='../x' RUNNER_TEMP="$T" "$HERE/handoff.sh" pack ) >/dev/null 2>&1
expect "a name that is a path is a mistake"      test $? = 2
FILES='../x 5' intake
expect "so is a file that is one"                test $? = 2

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
