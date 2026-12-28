#!/usr/bin/env bash
# Install the pinned Claude Code and write its path to $GITHUB_OUTPUT as `path`,
# which run-agent hands to claude-code-action instead of letting it install its own.
#
# The action's release pins a Claude Code version too, and can trail a new model by
# weeks. A version that does not know a model still runs it, green, on guessed
# settings: high effort instead of the model's default, and a 32K output cap instead
# of 128K. So the version moves here, with the models in pick-model/pick.sh.
#
# Installed the way the action does it, on every run: the official installer checks
# the binary's checksum, and a copy a job left behind on a self-hosted runner is
# never trusted.
#
# It never fails the step. With no path the action installs its own version, and the
# warning says what that costs.
#
# The marker comment is what Renovate reads (renovate.json), so it stays on the line
# directly above the version. test.sh puts a fake `curl` on PATH.
set -euo pipefail

# renovate: datasource=npm depName=@anthropic-ai/claude-code
CLAUDE_CODE_VERSION=2.1.358

: "${GITHUB_OUTPUT:=/dev/stdout}"
bin="$HOME/.local/bin/claude"

for attempt in 1 2 3; do
  # Read whole before it runs, so a download that broke off never does.
  if installer=$(curl -fsSL --retry 2 --connect-timeout 20 --max-time 60 https://claude.ai/install.sh) \
     && bash -s -- "$CLAUDE_CODE_VERSION" <<<"$installer" \
     && [[ "$("$bin" --version 2>/dev/null)" == "$CLAUDE_CODE_VERSION "* ]]; then
    echo "path=$bin" >> "$GITHUB_OUTPUT"
    echo "Claude Code $CLAUDE_CODE_VERSION is at $bin"
    exit 0
  fi
  [ "$attempt" = 3 ] || sleep "${RETRY_SECONDS:-5}"
done
echo "::warning title=Claude Code not pinned::Claude Code $CLAUDE_CODE_VERSION could not be installed, so claude-code-action installs its own version. If that one is older than the model, the run gets high effort and a 32K output cap."
