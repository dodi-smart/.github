#!/usr/bin/env bash
# Assert which tags a release run reports, against real git repositories: a bare
# origin, a clone that releases, and a second clone that re-runs the first one's
# commit, as a re-run's checkout does.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/released-tags-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
mkdir -p "$HOME"
git config --global user.name Test; git config --global user.email test@example.test
git config --global init.defaultBranch main; git config --global advice.detachedHead false
pass=0; fail=0
same() { if [ "$2" = "$3" ]; then printf '  ok   %s\n' "$1"; pass=$((pass + 1)); else printf '  FAIL %s (got %s, want %s)\n' "$1" "$2" "$3"; fail=$((fail + 1)); fi; }

n=0
fresh() { # an origin with one tagged release, and a clone with a new change pushed
  n=$((n + 1)); O="$WORK/$n.git"; W="$WORK/$n"
  git init -q --bare "$O"; git clone -q "$O" "$W" 2>/dev/null
  c "feat: start"; t v1.0.0; c "fix: change"; SHA=$(git -C "$W" rev-parse HEAD)
  git -C "$W" tag --list | sort > "$WORK/before"
}
c() { git -C "$W" commit -q --allow-empty -m "$1"; git -C "$W" push -q origin HEAD; }
t() { git -C "$W" tag "$1"; git -C "$W" push -q origin "$1"; }
# out [VAR=value ...] -> "released tag tags"
out() {
  : > "$WORK/out"
  (cd "$W" && env BEFORE="$WORK/before" BRANCH=main START="$SHA" RUN_ATTEMPT=1 GITHUB_OUTPUT="$WORK/out" "$@" "$HERE/released.sh") > "$WORK/log" 2>&1 || { echo "exit $?"; return; }
  echo "$(sed -n 's/^released=//p' "$WORK/out") $(sed -n 's/^tag=//p' "$WORK/out") $(sed -n 's/^tags=//p' "$WORK/out")"
}
# The runner of attempt 2: a new clone at the first attempt's commit, origin/main with it.
rerun() {
  W="$WORK/$n.again"; git clone -q "$O" "$W"
  git -C "$W" checkout -q -B main "$SHA"; git -C "$W" update-ref refs/remotes/origin/main "$SHA"
  git -C "$W" tag --list | sort > "$WORK/before"
}

fresh
same "no new tag: nothing released"            "$(out)" 'false  []'
c "chore(release): 1.0.1 [skip ci]"; t v1.0.1; git -C "$W" tag -f v1 >/dev/null
same "a new tag is released, an alias is not"  "$(out)" 'true v1.0.1 ["v1.0.1"]'
same "and the version has no v"                "$(sed -n 's/^version=//p' "$WORK/out")" 1.0.1
t v1.0.1-develop.1
same "a stable tag wins over a prerelease"     "$(out)" 'true v1.0.1 ["v1.0.1","v1.0.1-develop.1"]'
git -C "$W" checkout -q -b other; c "feat: elsewhere"; t v2.0.0; git -C "$W" checkout -q main
same "another branch's tag is not ours"        "$(out)" 'true v1.0.1 ["v1.0.1","v1.0.1-develop.1"]'

fresh; c "chore(release): core 1.0.0"; t core-v1.0.0; c "chore(release): app 0.3.0"; t app-v0.3.0
same "of two modules, the last released is the newest" "$(out)" 'true app-v0.3.0 ["app-v0.3.0","core-v1.0.0"]'

fresh; c "chore(release): 1.0.1 [skip ci]"; t v1.0.1; rerun
same "a re-run reports the release it already cut" "$(out RUN_ATTEMPT=2)" 'true v1.0.1 ["v1.0.1"]'
same "a first attempt does not"                "$(out)" 'false  []'
fresh; c "chore(release): core 1.0.0"; t core-v1.0.0; c "chore(release): app 0.3.0"; t app-v0.3.0; rerun
same "every module's, when there are several"  "$(out RUN_ATTEMPT=2)" 'true app-v0.3.0 ["app-v0.3.0","core-v1.0.0"]'
fresh; t v1.0.1; rerun
same "a tag on the change itself counts"       "$(out RUN_ATTEMPT=3)" 'true v1.0.1 ["v1.0.1"]'
# The first attempt stopped after core; the second one releases app.
fresh; t core-v1.0.0; rerun; t app-v0.3.0
same "a re-run that cuts another module reports both" "$(out RUN_ATTEMPT=2)" 'true core-v1.0.0 ["app-v0.3.0","core-v1.0.0"]'
same "a first attempt reports its own"         "$(out)" 'true app-v0.3.0 ["app-v0.3.0"]'
fresh; t core-v1.0.0; rerun; c "chore(release): app 0.3.0"; t app-v0.3.0
same "also when its release commit moved HEAD"  "$(out RUN_ATTEMPT=2)" 'true app-v0.3.0 ["app-v0.3.0","core-v1.0.0"]'
fresh; t core-v1.0.0; rerun; c "release app"; t app-v0.3.0
same "whatever that commit is called"          "$(out RUN_ATTEMPT=2)" 'true app-v0.3.0 ["app-v0.3.0","core-v1.0.0"]'
fresh; c "chore(release): 1.0.1"; t v1.0.1; c "docs: later"; rerun
same "an unreleased change on top does not hide it" "$(out RUN_ATTEMPT=2)" 'true v1.0.1 ["v1.0.1"]'
fresh; c "chore(release): 1.0.1"; t v1.0.1; c "fix: more"; c "chore(release): 1.0.2"; t v1.0.2; rerun
same "an old run is never reported over a newer release" "$(out RUN_ATTEMPT=2)" 'false  []'
fresh; rerun
same "a re-run with nothing cut reports nothing" "$(out RUN_ATTEMPT=2)" 'false  []'
fresh; c "chore(release): 1.0.1"; t v1.0.1; SHA=$(git -C "$W" rev-parse HEAD); rerun
same "nor does one on a release commit"        "$(out RUN_ATTEMPT=2)" 'false  []'

# The GitHub release a failed attempt did not reach. This gh knows the releases
# named in $WORK/releases and writes down each one it is asked to create.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
  'release list')   [ -z "${GH_UNREAD:-}" ] || exit 1; head -n 1 "$RELEASES" ;;
  'release view')   grep -qxF "$3" "$RELEASES" ;;
  'release create') [ -z "${GH_FAILS:-}" ] || exit 1; shift 2; echo "$*" >> "$RELEASES.new" ;;
esac
GH
chmod +x "$WORK/bin/gh"
export RELEASES="$WORK/releases"
made() { # made RELEASES [VAR=value ...] -> what gh was asked to create
  printf '%s' "$1" > "$RELEASES"; : > "$RELEASES.new"; shift
  out RUN_ATTEMPT=2 REPO=o/r GH_TOKEN=x PATH="$WORK/bin:$PATH" "$@" >/dev/null; paste -sd ';' - < "$RELEASES.new"
}
fresh; c "chore(release): core 1.0.0"; t core-v1.0.0; c "chore(release): app 0.3.0"; t app-v0.3.0-develop.1; rerun
same "a re-run publishes only the releases that are missing" "$(made $'v1.0.0\ncore-v1.0.0\n')" \
  'app-v0.3.0-develop.1 --repo o/r --verify-tag --generate-notes --prerelease'
same "and says what a re-run cannot make up for" "$(grep -c '^::warning title=Release finished by a re-run::.*app-v0.3.0-develop.1' "$WORK/log")" 1
fresh; t core-v1.0.0; rerun; t app-v0.3.0
same "also beside a module it cut itself"      "$(made $'v1.0.0\napp-v0.3.0\n')" 'core-v1.0.0 --repo o/r --verify-tag --generate-notes'
same "none in a repository that publishes none" "$(made '')" ''
same "and none without a token"                "$(made $'v1.0.0\n' GH_TOKEN=)" ''
made $'v1.0.0\n' GH_UNREAD=1 >/dev/null
same "releases that cannot be listed fail the step" "$(cat "$WORK/out")" ''
made $'v1.0.0\n' GH_FAILS=1 >/dev/null
same "one that cannot be published fails the step, and nothing is reported" "$(cat "$WORK/out")" ''

printf '%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
