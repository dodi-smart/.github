#!/usr/bin/env bash
# See action.yml. Env: WHOLE_JOB, and the runner's own GITHUB_WORKSPACE,
# RUNNER_TEMP, GITHUB_ENV and GITHUB_OUTPUT.
set -euo pipefail

home="${RUNNER_TEMP:?}/home"
rm -rf "${GITHUB_WORKSPACE:?}/.git" "$home"
mkdir -p "$home"
printf '[safe]\n\tdirectory = *\n' > "$home/.gitconfig"
echo "home=$home" >> "$GITHUB_OUTPUT"
[ "${WHOLE_JOB:-}" != true ] || { echo "HOME=$home"; echo "GIT_CONFIG_NOSYSTEM=1"; } >> "$GITHUB_ENV"
