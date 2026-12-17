# JSONC to JSON, read with `jq -Rs -f jsonc.jq`: drops // and /* */ comments
# and trailing commas, never inside a string, then parses the result. Invalid
# input fails jq, so the caller sees a non-zero exit. jq alone, no awk: macOS
# awk crashed now and then on the same character loop.
#
# Modes: 0 code, 1 string, 2 line comment, 3 block comment. `slash` holds a /
# seen in code until the next character says whether it opens a comment.
# `comma` is the output index of a comma not yet followed by anything but
# whitespace or comments; a } or ] turns it into a space.
def code($c):
  if $c == 34 then .m = 1 | .comma = null | .o += [$c]
  elif $c == 47 then .slash = true
  elif ($c == 32 or $c == 9 or $c == 10 or $c == 13) then .o += [$c]
  elif ($c == 125 or $c == 93) and .comma != null then .o[.comma] = 32 | .comma = null | .o += [$c]
  elif $c == 44 then .comma = (.o | length) | .o += [$c]
  else .comma = null | .o += [$c]
  end;

reduce explode[] as $c ({m: 0, o: [], esc: false, star: false, slash: false, comma: null};
  if .slash then
    .slash = false
    | if $c == 47 then .m = 2
      elif $c == 42 then .m = 3 | .star = false
      else .comma = null | .o += [47] | code($c)
      end
  elif .m == 1 then
    .o += [$c]
    | if .esc then .esc = false elif $c == 92 then .esc = true elif $c == 34 then .m = 0 else . end
  elif .m == 2 then
    if $c == 10 then .m = 0 | .o += [$c] else . end
  elif .m == 3 then
    if .star and $c == 47 then .m = 0 | .o += [32] else .star = ($c == 42) end
  else code($c)
  end)
# An unclosed /* */ is invalid, and a / left pending at the end is not a comment.
| if .m == 3 then error("unterminated block comment") elif .slash then .o += [47] else . end
| .o | implode | fromjson
