#!/usr/bin/env bash
# Assert which fix rounds count, and which Renovate configs let a fix be pushed.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/deps-facts-test.XXXXXX")" || exit 1
trap 'rm -rf "${WORK:?}"' EXIT
pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }
expect() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

FIX_EMAIL='41898282+github-actions[bot]@users.noreply.github.com'
# repo: a new checkout with one commit on origin/main. commit SUBJECT [TRAILERS]
n=0
repo() { n=$((n + 1)); R="$WORK/$n"; git init -q -b main "$R"; commit init; git -C "$R" update-ref refs/remotes/origin/main HEAD; }
commit() { git -C "$R" -c user.name=a -c user.email=a@example.com commit -q --allow-empty -m "$1" ${2:+-m "$2"}; }
facts() {
  : > "$WORK/out"
  ( cd "$R" && env -i PATH="$PATH" HOME="$WORK" BASE_REF=main FIX_EMAIL="$FIX_EMAIL" OWNER=o \
      GITHUB_OUTPUT="$WORK/out" bash "$HERE/facts.sh" ) > "$WORK/log" 2>&1
}
got() { sed -n "s/^$1=//p" "$WORK/out"; }
# cfg [FILE CONTENT]...: the facts of a checkout holding only these files.
cfg() {
  repo
  while [ $# -gt 0 ]; do mkdir -p "$(dirname "$R/$1")"; printf '%s\n' "$2" > "$R/$1"; shift 2; done
  facts
}

echo "== fix rounds =="
repo; facts
expect "a branch with no fix has none"                test "$(got fix-rounds)" = 0
expect "and says none"                                grep -qx none "$WORK/out"
repo; commit 'fix: old' 'Deps-Verify-Round: 1'; git -C "$R" update-ref refs/remotes/origin/main HEAD
commit 'chore(deps): bump x'; commit 'fix: adapt' 'Deps-Verify-Round: 1'; commit 'fix: talks about Deps-Verify-Round: 2'
facts
expect "only this PR's trailered commits count"       test "$(got fix-rounds)" = 1
expect "and are listed by subject"                    grep -qE '^[0-9a-f]+ fix: adapt$' "$WORK/out"
repo; commit 'Merge main' 'Deps-Verify-Regenerate: gen/old.ts'; commit 'fix: adapt' 'Deps-Verify-Round: 1'
commit 'Merge main' $'Deps-Verify-Regenerate: gen/b.ts\nDeps-Verify-Regenerate: gen/a.ts'
facts
expect "files to regenerate are those since the last round" test "$(got regenerate)" = 'gen/a.ts gen/b.ts'

echo "== may a fix be pushed =="
cfg
expect "a repo with no Renovate config may push" test "$(got fix-push)" = true
cfg renovate.json "{\"gitIgnoredAuthors\": [\"$FIX_EMAIL\"]}"
expect "gitIgnoredAuthors naming the fix author may push" test "$(got fix-push)" = true
cfg .github/renovate.json5 "{ extends: ['github>o/.github'] }"
expect "extending the shared preset may push" test "$(got fix-push)" = true
cfg .github/renovate.json5 '{ "extends": ["config:recommended", "github>o/.github#v1"] }'
expect "extending the preset at a tag may push" test "$(got fix-push)" = true
cfg renovate.json '{"extends": ["config:recommended"]}'
expect "a config that ignores nobody may not push" test "$(got fix-push)" = false
expect "and says which file to change" grep -qF 'gitIgnoredAuthors in renovate.json' "$WORK/out"
cfg renovate.json '{"extends": ["github>o/.github:other"]}'
expect "another preset of this repo is not the default one" test "$(got fix-push)" = false
cfg renovate.json '{"extends": ["github>elsewhere/.github"]}'
expect "another org's preset does not count" test "$(got fix-push)" = false
cfg renovate.json '{}' .github/renovate.json "{\"gitIgnoredAuthors\": [\"$FIX_EMAIL\"]}"
expect "the first config in Renovate's search order is the one read" test "$(got fix-push)" = false
cfg package.json "{\"name\": \"x\", \"renovate\": {\"gitIgnoredAuthors\": [\"$FIX_EMAIL\"]}}"
expect "a renovate key in package.json is read" test "$(got fix-push)" = true
cfg package.json '{"name": "x"}'
expect "a package.json without a renovate key is no config" test "$(got fix-push)" = true

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
