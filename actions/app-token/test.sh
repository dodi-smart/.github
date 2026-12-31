#!/usr/bin/env bash
# Run the `perms` step of action.yml as it is written there and assert the repos and
# levels it hands to the mint. BASH_BIN=/bin/bash runs it under the macOS bash 3.2.
# shellcheck disable=SC2016
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASH_BIN="${BASH_BIN:-bash}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/app-token-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }
expect() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

# The first `run: |` block, up to the first line indented less than its body.
awk '/^      run: \|$/ { on = 1; next } on && !/^        / && !/^$/ { exit } on { sub(/^        /, ""); print }' \
  "$HERE/action.yml" > "$WORK/perms.sh"

# perms ALL MORE PERMISSIONS; sets $code, output in $WORK/out
perms() {
  : > "$WORK/out"
  env -i PATH="$PATH" GITHUB_OUTPUT="$WORK/out" THIS=here ALL="$1" MORE="$2" PERMISSIONS="$3" \
    "$BASH_BIN" --noprofile --norc -e -o pipefail "$WORK/perms.sh" 2> "$WORK/err"
  code=$?
}
has() { [ "$code" = 0 ] && grep -qxF -- "$1" "$WORK/out"; }

echo "== repos"
expect "the step was found in action.yml" grep -q 'repos=' "$WORK/perms.sh"
perms false '' 'contents:write'
expect "no extra repository gives this one alone" has 'repos=here'
perms false 'b a' 'contents:write'
expect "extra repositories are added, comma separated" has 'repos=a,b,here'
perms false ' a  here ' 'contents:write'
expect "spare spaces and a repeated name are dropped" has 'repos=a,here'
perms true 'a' 'metadata:read'
expect "all-repositories leaves the list empty" has 'repos='
for p in '' 'contents:write' 'metadata:read issues:write' 'content:read'; do
  perms true '' "$p"
  expect "all-repositories refuses permissions '$p'" test "$code" = 1
done
# Linux has a newer bash, so only this line catches the array coming back there.
expect "no array expansion, which bash 3.2 fails on when empty" \
  test "$(grep -cF '[@]}' "$WORK/perms.sh")" = 0

echo "== permissions"
perms false '' 'contents:write members:read'
expect "a level that was asked for is passed on" has 'contents=write'
expect "a second one too" has 'members=read'
expect "one that was not asked for is empty" has 'issues='

echo
echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
