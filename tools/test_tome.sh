#!/usr/bin/env bash
# test_tome.sh — behavior tests for tools/tome.sh on a throwaway shelf (one EPUB, one PDF). Wired into tools/ci.sh.
set -uo pipefail
HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
ok() { printf '  ✔ %s\n' "$1"; pass=$((pass+1)); }
no() { printf '  ✘ %s\n' "$1" >&2; fail=$((fail+1)); }

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/harness-tometest.XXXXXX")"
trap 'rm -rf "$ROOT" "/tmp/tome-Unset_$$_"' EXIT
SHELF="$ROOT/shelf"; mkdir -p "$SHELF" "$ROOT/home" "$ROOT/tmp"

# A fixed HOME keeps the real fallback shelves out of the results.
tome() { HOME="$ROOT/home" TMPDIR="$ROOT/tmp" TOMES_DIR="$SHELF" bash "$HERE/tome.sh" "$@" 2>&1; }

# make_pdf <out> <page text>... : one text line per page, real xref offsets
make_pdf() {
  local out="$1"; shift
  local n=$# kids="" i=0 objs=() body off xref
  for ((i = 0; i < n; i++)); do kids+="$((4 + 2 * i)) 0 R "; done
  objs+=("<< /Type /Catalog /Pages 2 0 R >>")
  objs+=("<< /Type /Pages /Kids [ $kids] /Count $n >>")
  objs+=("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
  for text in "$@"; do
    local stream="BT /F1 12 Tf 72 720 Td ($text) Tj ET"
    objs+=("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents $((${#objs[@]} + 2)) 0 R >>")
    objs+=("<< /Length ${#stream} >>
stream
$stream
endstream")
  done
  body="%PDF-1.4"$'\n'; xref=""
  for ((i = 0; i < ${#objs[@]}; i++)); do
    off=$(printf '%s' "$body" | wc -c | tr -d ' ')
    xref+="$(printf '%010d 00000 n ' "$off")"$'\n'
    body+="$((i + 1)) 0 obj"$'\n'"${objs[$i]}"$'\n'"endobj"$'\n'
  done
  off=$(printf '%s' "$body" | wc -c | tr -d ' ')
  { printf '%s' "$body"
    printf 'xref\n0 %d\n0000000000 65535 f \n%s' "$(( ${#objs[@]} + 1 ))" "$xref"
    printf 'trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n' "$(( ${#objs[@]} + 1 ))" "$off"
  } > "$out"
}

make_pdf "$SHELF/Modeling Book.pdf" \
  "Contents" "Shared Language ........ 3" \
  "SHARED LANGUAGE" \
  "Use one name for one concept in talk and in code."
# make_pdf puts one line per page, so the contents line sits on page 2 and the heading on page 3.

E="$ROOT/epub"; mkdir -p "$E/OEBPS"
printf 'application/epub+zip' > "$E/mimetype"
printf '<ncx><navMap><navPoint><navLabel><text>Blocks</text></navLabel><content src="ch1.xhtml"/></navPoint></navMap></ncx>' > "$E/OEBPS/toc.ncx"
printf '<html><body><p>A block is a chunk of code you attach to a method call.</p></body></html>' > "$E/OEBPS/ch1.xhtml"
(cd "$E" && zip -q -X -r "$SHELF/Ruby Notes.epub" mimetype OEBPS)
printf 'not a pdf' > "$SHELF/Broken Scan.pdf"

echo "tome (epub):"
out="$(tome list)"; [[ "$out" == *"Ruby Notes.epub"* ]] && ok "list shows the epub" || no "list misses the epub: $out"
out="$(tome search ruby "chunk of code")"; [[ "$out" == *"attach to a method call"* ]] && ok "epub search finds text" || no "epub search: $out"
out="$(tome chapter ruby Blocks)"; [[ "$out" == *"chunk of code"* ]] && ok "epub chapter prints the section" || no "epub chapter: $out"
if mkdir "/tmp/tome-Unset_$$_" 2>/dev/null && rmdir "/tmp/tome-Unset_$$_"; then
  cp "$SHELF/Ruby Notes.epub" "$SHELF/Unset $$.epub"
  out="$(env -u TMPDIR HOME="$ROOT/home" TOMES_DIR="$SHELF" bash "$HERE/tome.sh" search "unset $$" "chunk of code" 2>&1)"
  [[ "$out" == *"attach to a method call"* ]] && ok "epub search works with TMPDIR unset" || no "epub search without TMPDIR: $out"
else
  echo "  - SKIP the unset-TMPDIR test: /tmp isn't writable here"
fi

echo "tome (pdf):"
out="$(tome list)"; [[ "$out" == *"Modeling Book.pdf"* && "$out" != *"Modeling Book.pdf  [not downloaded]"* ]] \
  && ok "list shows the pdf as readable" || no "list and the pdf: $out"
[[ "$out" == *"Broken Scan.pdf  [not downloaded]"* ]] && ok "list flags a file that is not a pdf" || no "broken pdf not flagged: $out"
out="$(tome find modeling)"; [[ "$out" == *"Modeling Book.pdf"* ]] && ok "find locates the pdf" || no "find: $out"

if command -v pdftotext >/dev/null 2>&1; then
  out="$(tome toc modeling)"; [[ "$out" == *"Shared Language ........ 3"* ]] && ok "toc prints the contents line" || no "toc: $out"
  out="$(tome search modeling "one name")"; [[ "$out" == "p.4:"*"one name for one concept"* ]] \
    && ok "search hit carries its page index" || no "search: $out"
  out="$(tome chapter modeling "shared language")"
  [[ "$out" == *"SHARED LANGUAGE"* && "$out" == *"one name"* && "$out" != *"........"* ]] \
    && ok "chapter skips the contents page and prints the section" || no "chapter: $out"
  out="$(tome chapter modeling "no such heading")"; rc=$?
  [ "$rc" = 1 ] && [[ "$out" == *"no page matches"* ]] && ok "chapter miss -> exit 1 with a reason" || no "chapter miss rc=$rc: $out"
  out="$(tome search broken "x")"; rc=$?
  [ "$rc" = 3 ] && [[ "$out" == *"NOT DOWNLOADED"* ]] && ok "unreadable pdf -> exit 3" || no "broken pdf rc=$rc: $out"
else
  echo "  - SKIP pdf text tests: pdftotext not installed"
fi

# Only the tools this path needs: on Linux pdftotext itself lives in /usr/bin.
mkdir "$ROOT/bin"; for c in bash find sort head stat; do ln -s "$(command -v "$c")" "$ROOT/bin/$c"; done
out="$(PATH="$ROOT/bin" tome search modeling "one name")"; rc=$?
[ "$rc" = 4 ] && [[ "$out" == *"brew install poppler"* ]] && ok "no pdftotext -> exit 4 with install hint" || no "no pdftotext rc=$rc: $out"

echo
if [ "$fail" = 0 ]; then echo "OK: tome tests passed ($pass)."; else echo "FAIL: $fail tome test(s) failed ($pass passed)." >&2; exit 1; fi
