#!/usr/bin/env bash
# Remove a Rust `target` that is a link or a file, so the Actions cache never
# holds one. mr-boxington (mise's `mr_boxington`) makes `target` a link into its
# store; rust-cache saves the link alone, and every restore after that fails
# cargo with "Not a directory". Only the link goes, never what it points at.
# A `target` the repository tracks is left alone. Warns and never fails. See
# the README, Caches.
#
# Usage: rust-target-guard.sh   (from the workspace rust-cache saves)
set -uo pipefail
if { [ -L target ] || { [ -e target ] && [ ! -d target ]; }; } \
   && ! git ls-files --error-unmatch target > /dev/null 2>&1; then
  rm -f -- target
  echo "::warning title=Relocated Rust target::target was a link or a file, not a directory (a relocated build directory, or a cache entry saved with one); removed it so cargo builds into a real target/ and the cache never holds the link."
fi
exit 0
