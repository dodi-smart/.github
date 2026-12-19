#!/usr/bin/env bash
# A task list in a comment, read as state. Each item carries a hidden id,
# `- [ ] text <!-- item:<id> -->`, so a box is found by its id and never by its
# position or wording. A line in a code fence is never an item, and a repeated
# id keeps its first line.
#
#   tasks.sh parse      < BODY        -> {"<id>": {"checked": bool, "text": "..."}}
#   tasks.sh parse-many < JSON_ARRAY  -> one parse per body in the array, in
#                                        order; a null body parses as {}
set -euo pipefail

# An awk regex literal, spliced into the program: awk -v would process its
# backslashes, and BSD awk turns `\[` into `[`.
ITEM='/^[ \t]*[-*+][ \t]+\[[ xX]\][ \t].*<!--[ \t]*item:[A-Za-z0-9._-]+[ \t]*-->[ \t]*$/'

# n<TAB>id<TAB>checked<TAB>text for each item outside a code fence, n counting
# the bodies, which a line holding only RS (\036) separates. A body edited in a
# browser arrives with CRLF line ends.
items_tsv() {
  awk '
    { sub(/\r$/, "") }
    $0 == "\036" { n++; fence = 0; next }
    /^[ \t]*(```|~~~)/ { fence = !fence; next }
    fence { next }
    '"$ITEM"' {
      line = $0
      id = line; sub(/.*<!--[ \t]*item:/, "", id); sub(/[ \t]*-->[ \t]*$/, "", id)
      box = line; sub(/^[ \t]*[-*+][ \t]+\[/, "", box); checked = (substr(box, 1, 1) != " ")
      text = line; sub(/^[ \t]*[-*+][ \t]+\[[ xX]\][ \t]+/, "", text); sub(/[ \t]*<!--[ \t]*item:.*$/, "", text)
      printf "%d\t%s\t%d\t%s\n", n + 0, id, checked, text
    }'
}

# The rows of items_tsv grouped into N objects.
group() {
  jq -Rn --argjson n "$1" '[inputs | split("\t")] as $rows
    | [range(0; $n) as $i | reduce ($rows[] | select(.[0] == ($i | tostring))) as $r ({};
        if has($r[1]) then . else . + {($r[1]): {checked: ($r[2] == "1"), text: ($r[3:] | join("\t"))}} end)]'
}

case "${1:-}" in
  parse) items_tsv | group 1 | jq '.[0]' ;;
  parse-many)
    bodies=$(cat)
    jq -r '.[] | (. // "") + "\n\u001e"' <<<"$bodies" | items_tsv | group "$(jq length <<<"$bodies")" ;;
  *) echo "usage: tasks.sh parse | parse-many" >&2; exit 2 ;;
esac
