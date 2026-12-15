#!/usr/bin/env bash
# Sets one value in a YAML file by its dotted path, changing that line only:
#
#   scripts/set-value.sh codacy/values.yaml global.codacy.installation.version v20.0.0-RC-0
#
# The release targets (Makefile: update_docs_versions, update_internals_versions) used `ytool -e`, which rewrites the
# whole file and reformats its flow-style lists and maps. This keeps every other line as it is, so a release branch's
# diff shows only the versions. The path must name a key whose value sits on the key's own line, and must match exactly
# one line, or the script fails without changing the file. Keys only: list items can't be addressed.
set -euo pipefail

file="${1:?usage: set-value.sh <file> <dotted.path> <value>}"
path="${2:?usage: set-value.sh <file> <dotted.path> <value>}"
value="${3?usage: set-value.sh <file> <dotted.path> <value>}"

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
awk -v path="$path" -v value="$value" '
  BEGIN { n = split(path, want, ".") }
  {
    line = $0
    if (match(line, /^ *[A-Za-z0-9_.-]+:( |$)/)) {
      indent = match(line, /[^ ]/) - 1
      key = substr(line, indent + 1)
      sub(/:.*/, "", key)
      while (depth > 0 && ind[depth] >= indent) depth--
      depth++; ind[depth] = indent; keys[depth] = key
      if (depth == n) {
        same = 1
        for (i = 1; i <= n; i++) if (keys[i] != want[i]) { same = 0; break }
        if (same) {
          rest = substr(line, indent + length(key) + 2)
          if (rest ~ /^ *$/ || rest ~ /^ *[|>]/) { print "set-value: " path " has no value on its own line" > "/dev/stderr"; bad = 1 }
          comment = ""
          if (match(rest, / #.*/)) comment = substr(rest, RSTART)
          line = substr(line, 1, indent) key ": " value comment
          found++
        }
      }
    }
    print line
  }
  END {
    if (bad) exit 1
    if (found != 1) { print "set-value: " path " matches " found + 0 " lines in " FILENAME ", not 1" > "/dev/stderr"; exit 1 }
  }
' "$file" > "$tmp"
cat "$tmp" > "$file"
