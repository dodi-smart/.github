#!/usr/bin/env bash
# What a release run gets from install.sh: semantic-release on PATH with every
# default plugin, a caller's checkout left exactly as it was, and a dry run then
# a release to a local remote, both from a directory that has no node_modules of
# its own. Those runs are the ones that matter. A plugin or a preset found only
# because it sat in the checkout would fail here and pass everywhere else.
#
# Needs the network (npm ci). Run from anywhere: ./actions/release-tooling/test.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/release-tooling-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

prefix="$tmp/prefix"
export GITHUB_PATH="$tmp/path" GITHUB_ENV="$tmp/env"
: > "$GITHUB_PATH"; : > "$GITHUB_ENV"

"$here/install.sh" "$here" "$prefix"

grep -qx "$prefix/node_modules/.bin" "$GITHUB_PATH" \
  || { echo "FAIL: semantic-release's bin directory is not on PATH"; exit 1; }
grep -q "^NODE_PATH=$prefix/node_modules" "$GITHUB_ENV" \
  || { echo "FAIL: NODE_PATH does not name the prefix"; exit 1; }

# The cache-hit path: a second call reuses the tree and installs nothing.
touch "$prefix/node_modules/.marker"
"$here/install.sh" "$here" "$prefix"
[ -f "$prefix/node_modules/.marker" ] || { echo "FAIL: a second run reinstalled over a ready prefix"; exit 1; }

# A caller's checkout: a manifest with a dependency, and a repo with one
# releasable commit. Nothing may be added to it by the tooling.
work="$tmp/work"
remote="$tmp/remote.git"
mkdir -p "$work"
cd "$work"
cat > package.json <<'JSON'
{ "name": "consumer", "version": "0.0.0", "private": true, "dependencies": { "left-pad": "1.3.0" } }
JSON
# A CommonJS config that require()s a plugin package by name, as some callers'
# configs do. It resolves through NODE_PATH, and only there. Not the preset:
# conventional-changelog-conventionalcommits v10 exports an `import` condition
# only, so no CommonJS config can require() it however it is resolved.
cat > .releaserc.js <<'JS'
require("semantic-release-scope-filter");
module.exports = {
  branches: ["main"],
  plugins: [
    ["semantic-release-scope-filter", { scopes: ["app"], filterOutMissingScope: true }],
    ["@semantic-release/commit-analyzer", { preset: "conventionalcommits" }],
    ["@semantic-release/release-notes-generator", { preset: "conventionalcommits" }],
    ["@semantic-release/changelog", { changelogFile: "CHANGELOG.md" }],
    ["@semantic-release/npm", { npmPublish: false }],
    ["@semantic-release/exec", { prepareCmd: "true" }],
    ["@semantic-release/git", { assets: ["CHANGELOG.md", "package.json"] }],
  ],
};
JS
git init -q -b main .
git config user.name test
git config user.email test@example.com
git init -q --bare -b main "$remote"
git remote add origin "file://$remote"
git add -A
git commit -q -m "feat(app): first"
git push -q origin main

before=$(git status --porcelain | shasum)
# Without the runner's own CI variables: in Actions, semantic-release would read
# the branch from the PR under test instead of this scratch repository.
release() {
  env -u GITHUB_ACTIONS -u GITHUB_REF -u GITHUB_HEAD_REF -u GITHUB_EVENT_NAME -u GITHUB_EVENT_PATH -u CI \
    PATH="$prefix/node_modules/.bin:$PATH" NODE_PATH="$prefix/node_modules" \
    semantic-release --no-ci "$@"
}
release --dry-run > "$tmp/out" 2>&1 \
  || { cat "$tmp/out"; echo "FAIL: semantic-release did not run"; exit 1; }
grep -q "Release 1.0.0 would be published" "$tmp/out" \
  || { cat "$tmp/out"; echo "FAIL: semantic-release found no release in a feat commit"; exit 1; }

[ ! -e node_modules ] || { echo "FAIL: the run created a node_modules in the checkout"; exit 1; }
[ "$(git status --porcelain | shasum)" = "$before" ] \
  || { echo "FAIL: the run changed the checkout"; exit 1; }

# A real release to the scratch remote. The npm plugin writes the version by
# running `npm`, a step a dry run never reaches. The tooling must hold no npm of
# its own, so this is the runner's.
[ ! -e "$prefix/node_modules/.bin/npm" ] || { echo "FAIL: the tooling puts its own npm ahead of the runner's"; exit 1; }
release > "$tmp/out" 2>&1 || { cat "$tmp/out"; echo "FAIL: the release did not finish"; exit 1; }
[ "$(git --git-dir="$remote" show main:package.json | jq -r .version)" = 1.0.0 ] \
  || { cat "$tmp/out"; echo "FAIL: the released package.json does not carry the new version"; exit 1; }

# A caller that names its own packages gets exactly those.
custom="$tmp/custom"
"$here/install.sh" "$here" "$custom" "semantic-release@25 @semantic-release/changelog"
[ -x "$custom/node_modules/.bin/semantic-release" ] || { echo "FAIL: custom install has no semantic-release"; exit 1; }
[ -d "$custom/node_modules/@semantic-release/changelog" ] || { echo "FAIL: custom install lost a requested package"; exit 1; }

echo "PASS: release tooling installs outside the checkout and runs"
