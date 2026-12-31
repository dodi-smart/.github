// The two lockfiles a release installs from: the workspace root's (the shared
// config and this repo's own release) and actions/release-tooling's.
// Neither may hold a copy of the npm CLI. AGENTS.md says why, and what the
// override in each manifest does about it.

import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

for (const dir of ["", "actions/release-tooling/"]) {
  const { packages } = JSON.parse(readFileSync(new URL(`../../${dir}package-lock.json`, import.meta.url), "utf8"));
  const entries = Object.entries(packages).filter(([path]) => path.includes("node_modules/"));

  test(`${dir}package-lock.json holds no copy of the npm CLI`, () => {
    // An aliased entry carries the real package in `name`.
    const copies = entries
      .filter(([path, { name }]) => (name ?? path.split("node_modules/").at(-1)) === "npm" || path.includes("node_modules/npm/"))
      .map(([path]) => path);
    assert.deepEqual(copies, [], `check the npm override in ${dir}package.json, delete these entries, then regenerate the lockfile`);
  });

  test(`${dir}package-lock.json resolves only to the npm registry or the workspace`, () => {
    const others = entries
      .filter(([, { resolved, link }]) => !(link && resolved === "semantic-release") && !resolved?.startsWith("https://registry.npmjs.org/"))
      .map(([path, { resolved }]) => `${path}: ${resolved}`);
    assert.deepEqual(others, []);
  });
}
