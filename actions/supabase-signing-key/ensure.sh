#!/usr/bin/env bash
# Give a clean checkout the local JWT signing key its config names.
#
# A repo may point `[auth] signing_keys_path` in its Supabase config at a
# git-ignored file, generated once per developer checkout. On a clean CI
# checkout that file is missing, and the CLI refuses to load the config at all:
# `db start` and `db schema declarative sync` both fail before they do anything.
# This writes a throwaway ES256 development key there. It is never imported
# anywhere and dies with the runner.
#
# Does nothing when the config sets no path, names it through env(), or the
# file already exists. Only the local [auth] section counts, never
# [remotes.*.auth]. The path is relative to supabase/, as the CLI reads it.
set -euo pipefail

# CLI 3.7+ `supabase init` writes supabase/config.jsonc, earlier ones
# supabase/config.toml, and the CLI reads the .jsonc when both exist.
if [ -f supabase/config.jsonc ]; then config=supabase/config.jsonc
elif [ -f supabase/config.toml ]; then config=supabase/config.toml
else echo "no supabase/config.jsonc or config.toml, nothing to prepare"; exit 0
fi

if [ "$config" = supabase/config.jsonc ]; then
  # Only the top-level auth object is local; remotes.<name>.auth never counts.
  path="$(jq -cRs -f "$(dirname "${BASH_SOURCE[0]}")/jsonc.jq" "$config" | jq -r '(.auth? | objects | .signing_keys_path) // empty | strings')" \
    || { echo "::error::could not read $config as JSONC"; exit 1; }
else
  # A header may carry a trailing comment, and a TOML value may be a basic
  # ("...") or a literal ('...') string.
  path="$(awk -v q="'" '
    /^[[:space:]]*\[/ { sec = $0; sub(/#.*/, "", sec); gsub(/[[:space:]]/, "", sec); next }
    sec == "[auth]" && /^[[:space:]]*signing_keys_path[[:space:]]*=/ {
      sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]*(#.*)?$/, ""); gsub(/^"|"$/, ""); gsub("^" q "|" q "$", ""); print; exit
    }' "$config")"
fi

if [ -z "$path" ]; then echo "${config#supabase/} sets no signing_keys_path"; exit 0; fi
case "$path" in env\(*) echo "signing_keys_path comes from $path; left to the caller"; exit 0 ;; esac

case "$path" in /*) file="$path" ;; *) file="supabase/${path#./}" ;; esac
if [ -s "$file" ]; then echo "$file exists"; exit 0; fi

mkdir -p "$(dirname "$file")"
umask 077
echo '[]' > "$file"
supabase gen signing-key --append
echo "::notice::wrote a throwaway development signing key to $file, which ${config#supabase/} names and the checkout lacks"
