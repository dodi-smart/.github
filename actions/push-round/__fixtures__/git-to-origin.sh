#!/usr/bin/env bash
# git-to-origin.sh DIR ORIGIN: writes DIR/git, a `git` to put first on PATH that
# sends the App token's GitHub URL for o/r to the local ORIGIN, so a test's push
# with a token runs to its end.
set -euo pipefail
mkdir -p "$1"
# shellcheck disable=SC2016  # expanded by the git it writes
printf '#!/usr/bin/env bash\na=()\nfor x in "$@"; do case "$x" in https://x-access-token:*@github.com/o/r.git) x=%q ;; esac; a+=("$x"); done\nexec %q "${a[@]}"\n' \
  "$2" "$(command -v git)" > "$1/git"
chmod +x "$1/git"
