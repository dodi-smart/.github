#!/usr/bin/env bash
# Assert that git in the job after fresh.sh runs no hook and reads no setting an
# earlier job left in the workspace or the home.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fresh-git-test.XXXXXX")" || exit 1
trap 'rm -rf "${WORK:?}"' EXIT
pass=0; fail=0
expect() { local name="$1"; shift; if "$@"; then printf '  ok   %s\n' "$name"; pass=$((pass + 1)); else printf '  FAIL %s\n' "$name"; fail=$((fail + 1)); fi; }

WS="$WORK/ws" TEMP="$WORK/temp" OLD="$WORK/old-home"
mkdir -p "$WS" "$TEMP/home" "$OLD/hooks"
hook() { printf '#!/bin/sh\ntouch "%s"\n' "$WORK/ran" > "$1"; chmod +x "$1"; }
HOME="$OLD" git init -q "$WS"
hook "$WS/.git/hooks/post-commit"; hook "$OLD/hooks/post-commit"
HOME="$OLD" git config --global core.hooksPath "$OLD/hooks"
echo stale > "$TEMP/home/stale"; echo kept > "$WS/file"

run() { : > "$WORK/env"; : > "$WORK/out"
  GITHUB_WORKSPACE="$WS" RUNNER_TEMP="$TEMP" GITHUB_ENV="$WORK/env" GITHUB_OUTPUT="$WORK/out" WHOLE_JOB="$1" "$HERE/fresh.sh"; }

run true
expect "the workspace's .git is gone"             test ! -e "$WS/.git"
expect "its files are left for the checkout"      test -e "$WS/file"
expect "the home is empty but for git's one line" test "$(ls -A "$TEMP/home")" = .gitconfig
expect "every later step gets it"                 test "$(cat "$WORK/env")" = "HOME=$TEMP/home
GIT_CONFIG_NOSYSTEM=1"
expect "and it is an output"                      test "$(cat "$WORK/out")" = "home=$TEMP/home"

# The next steps, on a workspace git takes for another user's.
later() { env HOME="$TEMP/home" GIT_CONFIG_NOSYSTEM=1 GIT_TEST_ASSUME_DIFFERENT_OWNER=1 git -C "$WS" "$@"; }
later init -q; later add file; later -c user.name=a -c user.email=a@example.com commit -q -m one
expect "git works there"                          test "$(later log --format=%s)" = one
expect "and no hook of the earlier job ran"       test ! -e "$WORK/ran"

run false
expect "a job that keeps its home gets no other"  test ! -s "$WORK/env"
expect "and the home as an output"                test "$(cat "$WORK/out")" = "home=$TEMP/home"

( unset GITHUB_WORKSPACE; RUNNER_TEMP="$TEMP" "$HERE/fresh.sh" ) >/dev/null 2>&1
expect "no workspace is an error, never /.git"    test $? != 0

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
