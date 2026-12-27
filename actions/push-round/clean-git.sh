#!/usr/bin/env bash
# Git that takes nothing from the checkout's own git dir but its commits. Two uses:
#
#   . clean-git.sh                sourced: `git` in this shell and its children
#                                 runs no hook or monitor and reads no replace
#                                 ref. isolate_checkout then drops every other
#                                 setting of the checkout but the few in KEEP
#   clean-git.sh ls-remote|push … run: one command that carries a token, from a
#                                 throwaway git dir that only borrows the
#                                 checkout's objects
#
# A checkout's config, hooks and replace refs change what a git command runs,
# connects to and shows. A check must see the commits as they are pushed, and a
# token must go only where the caller said, so neither depends on them.

# Command-level config, which wins over every file.
export GIT_NO_REPLACE_OBJECTS=1
export GIT_CONFIG_COUNT=5
export GIT_CONFIG_KEY_0=core.hooksPath   GIT_CONFIG_VALUE_0=/dev/null
export GIT_CONFIG_KEY_1=core.fsmonitor   GIT_CONFIG_VALUE_1=false
export GIT_CONFIG_KEY_2=commit.gpgSign   GIT_CONFIG_VALUE_2=false
# A path is matched as it is written, not as git escapes a non-ASCII one.
export GIT_CONFIG_KEY_3=core.quotePath   GIT_CONFIG_VALUE_3=false
# isolate_checkout drops the user's own config, which may be what trusts a mounted checkout.
export GIT_CONFIG_KEY_4=safe.directory   GIT_CONFIG_VALUE_4='*'

# What a checkout needs to be read: its format, its files, its origin. A list of
# what to keep, because the settings that run a command or change a diff are
# many and grow with git.
KEEP='^(core\.(repositoryformatversion|bare|filemode|ignorecase|precomposeunicode|symlinks|sparsecheckout|sparsecheckoutcone)'
KEEP+='|extensions\.(objectformat|compatobjectformat|refstorage|partialclone|noop|preciousobjects|relativeworktrees)'
KEEP+='|remote\.origin\.(url|fetch|promisor|partialclonefilter)|user\.(name|email))$'
# Rewrites the checkout's config in place, for good, so call it in a job's
# checkout and never at the top of a script a person may run in a clone.
isolate_checkout() {
  local dir new entry
  export GIT_CONFIG_GLOBAL=/dev/null
  dir="$(cd "$(git rev-parse --git-common-dir)" && pwd)"
  new="$(mktemp "$dir/config.XXXXXX")"
  while IFS= read -r -d '' entry; do
    git config -f "$new" --add "${entry%%$'\n'*}" "${entry#*$'\n'}"
  done < <(git config -f "$dir/config" -z --get-regexp "$KEEP")
  mv -f "$new" "$dir/config"
  rm -f "$dir/config.worktree" "$dir/info/attributes" "$dir/info/grafts"
}

# Sourced: that is all.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

set -euo pipefail
objects="$(cd "$(git rev-parse --git-path objects)" && pwd)"
shallow="$(git rev-parse --git-path shallow)"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
clean="$(mktemp -d "${TMPDIR:-/tmp}/clean-git.XXXXXX")"
trap 'rm -rf "$clean"' EXIT
git init -q --bare --template= "$clean"
mkdir -p "$clean/objects/info"
printf '%s\n' "$objects" > "$clean/objects/info/alternates"
[ ! -f "$shallow" ] || cp "$shallow" "$clean/shallow"
git --git-dir="$clean" "$@"
