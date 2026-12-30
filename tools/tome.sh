#!/usr/bin/env bash
# tome.sh — read the reference bookshelf (EPUBs and PDFs) for agents, in place.
# Scans several roots so your books are reachable WITHOUT copying.
# epub = zip; text is de-tagged on the way out. pdf = text via pdftotext (poppler).
#
#   tome.sh list                       # every book across all roots
#   tome.sh find <name>                # locate a book by fuzzy name
#   tome.sh toc <book>                 # clean table of contents
#   tome.sh search <book> <regex>      # grep the book, with context (de-tagged)
#   tome.sh chapter <book> <toc-text>  # print the section whose TOC entry matches
#
# <book> is a fuzzy name fragment (first match wins). Quote multi-word names.
# Note: Apple Books *store purchases* are DRM'd and won't extract; sideloaded epubs are fine.
# PDFs have no machine TOC here: `toc` prints the dot-leader lines of the printed contents page,
# `search` prefixes each hit with its PDF page index (p.N), and `chapter` prints the first page
# whose text matches outside the contents, plus the two pages after it.
#
# BOOKS ARE NOT SHIPPED (they're copyrighted). Point at your own shelf with
# TOMES_DIR (a colon-separated list of directories), e.g. in your shell rc or
# settings.json env:  export TOMES_DIR="$HOME/books:$HOME/Documents/books"
# The standard macOS locations below are also scanned when present.

set -u

ROOTS=()
# Your configured shelf (colon-separated), highest priority.
if [ -n "${TOMES_DIR:-}" ]; then
  IFS=':' read -r -a _tomes_dirs <<< "$TOMES_DIR"
  ROOTS+=("${_tomes_dirs[@]}")
fi
# Standard fallbacks (scanned only if they exist). Set TOMES_DIR to point at your own shelf;
# these are just common macOS locations tried when it's unset.
ROOTS+=(
  "$HOME/Documents/books"
  "$HOME/books"
  "$HOME/Library/Mobile Documents/iCloud~com~apple~iBooks/Documents"
  "$HOME/Library/Mobile Documents/com~apple~CloudDocs/Downloads"
)

_all() { for r in "${ROOTS[@]}"; do [ -d "$r" ] && find "$r" -maxdepth 1 \( -iname '*.epub' -o -iname '*.pdf' \) 2>/dev/null; done; }

_resolve() {  # fuzzy name -> first matching book path
  local q="$1" r hit
  for r in "${ROOTS[@]}"; do
    [ -d "$r" ] || continue
    hit="$(find "$r" -maxdepth 1 \( -iname "*$q*.epub" -o -iname "*$q*.pdf" \) 2>/dev/null | sort | head -1)"
    [ -n "$hit" ] && { printf '%s\n' "$hit"; return 0; }
  done
  return 1
}

_extract() {  # epub -> a dir of content. Zip file: unzip to tmp. Exploded dir: use as-is.
  local epub="$1" d
  if [ -d "$epub" ]; then printf '%s\n' "$epub"; return 0; fi
  d="${TMPDIR:-/tmp}/tome-$(basename "$epub" .epub | tr -c 'A-Za-z0-9' _)"
  [ -d "$d" ] || { mkdir -p "$d"; unzip -o -q "$epub" -d "$d" 2>/dev/null; }
  printf '%s\n' "$d"
}

_strip() { sed 's/<[^>]*>/ /g' | tr -s ' \t' ' ' | grep -vE '^ *$'; }

_is_pdf() { case "$1" in *.[pP][dD][fF]) return 0 ;; esac; return 1; }

_pdf_text() {  # pdf -> cached layout text; pages are separated by form feeds
  local pdf="$1" t
  t="${TMPDIR:-/tmp}/tome-$(basename "$pdf" | tr -c 'A-Za-z0-9' _).txt"
  if [ ! -s "$t" ]; then
    pdftotext -layout "$pdf" "$t.part" 2>/dev/null && mv "$t.part" "$t" \
      || { rm -f "$t.part"; echo "pdftotext could not read: $pdf" >&2; return 3; }
  fi
  printf '%s\n' "$t"
}

# GNU first: BSD rejects -c with no stdout; GNU reads -f as "file system status".
_has_blocks() { [ "$(stat -c %b "$1" 2>/dev/null || stat -f %b "$1" 2>/dev/null || echo 0)" -gt 0 ]; }

# A book is readable whether it's a .epub zip file OR an exploded .epub directory
# (Apple Books stores them unpacked). iCloud stubs have 0 blocks and fail both.
_readable() {
  if _is_pdf "$1"; then
    _has_blocks "$1" && [ "$(head -c 4 "$1" 2>/dev/null)" = "%PDF" ]
  elif [ -d "$1" ]; then
    [ -f "$1/mimetype" ] || find "$1" \( -iname '*.xhtml' -o -iname '*.html' \) 2>/dev/null | grep -q .
  else
    _has_blocks "$1" && unzip -l "$1" >/dev/null 2>&1
  fi
}
_guard() {
  _readable "$1" || { echo "NOT DOWNLOADED (iCloud stub?) — materialize it locally first: $1" >&2; exit 3; }
  if _is_pdf "$1" && ! command -v pdftotext >/dev/null 2>&1; then
    echo "PDF needs pdftotext (poppler) — install it (brew install poppler) to read: $1" >&2; exit 4
  fi
}

_DOTS='\.{4,}[[:space:]]*[0-9ivxlc]+[[:space:]]*$'

_pdf_search() {  # each hit as "p.N: line", N = PDF page index
  awk -v pat="$2" 'BEGIN { p = 1; pat = tolower(pat) }
    { p += gsub(/\f/, "") } tolower($0) ~ pat { gsub(/[ \t]+/, " "); print "p." p ":" $0 }' "$1" | head -25
}

_pdf_chapter() {  # first page matching outside the contents, plus the next two
  local start
  start="$(awk -v pat="$2" -v dots="$_DOTS" 'BEGIN { p = 1; pat = tolower(pat) }
    { p += gsub(/\f/, "") } tolower($0) ~ pat && $0 !~ dots { print p; exit }' "$1")"
  [ -n "$start" ] || return 1
  awk -v s="$start" 'BEGIN { p = 1 } { p += gsub(/\f/, "") } p >= s && p <= s + 2' "$1" | tr -s ' \t' ' ' | grep -vE '^ *$'
}

cmd="${1:-}"; shift || true
case "$cmd" in
  list)   _all | sort | while IFS= read -r f; do _readable "$f" && echo "$f" || echo "$f  [not downloaded]"; done ;;
  find)   q="${1:?usage: tome.sh find <name>}"; _all | grep -i "$q" || { echo "no match: $q" >&2; exit 1; } ;;
  toc)
    book="$(_resolve "${1:?usage: tome.sh toc <book>}")" || { echo "not found: ${1:-}" >&2; exit 1; }
    _guard "$book"
    if _is_pdf "$book"; then
      t="$(_pdf_text "$book")" || exit 3
      grep -E "$_DOTS" "$t" | tr -s ' \t' ' ' | head -200 | grep . || { echo "no TOC found" >&2; exit 1; }
      exit 0
    fi
    d="$(_extract "$book")"; ncx="$(find "$d" \( -iname 'toc.ncx' -o -iname 'nav*.xhtml' \) 2>/dev/null | head -1)"
    [ -n "$ncx" ] && _strip < "$ncx" || { echo "no TOC found" >&2; exit 1; } ;;
  search)
    book="$(_resolve "${1:?usage: tome.sh search <book> <regex>}")" || { echo "not found: ${1:-}" >&2; exit 1; }
    pat="${2:?usage: tome.sh search <book> <regex>}"; _guard "$book"
    if _is_pdf "$book"; then t="$(_pdf_text "$book")" || exit 3; _pdf_search "$t" "$pat"; exit 0; fi
    d="$(_extract "$book")"
    grep -rhiE ".{0,60}${pat}.{0,90}" "$d" --include='*.xhtml' --include='*.html' 2>/dev/null | _strip | head -25 ;;
  chapter)
    book="$(_resolve "${1:?usage: tome.sh chapter <book> <toc-text>}")" || { echo "not found: ${1:-}" >&2; exit 1; }
    pat="${2:?usage: tome.sh chapter <book> <toc-text>}"; _guard "$book"
    if _is_pdf "$book"; then
      t="$(_pdf_text "$book")" || exit 3
      _pdf_chapter "$t" "$pat" || { echo "no page matches: $pat" >&2; exit 1; }
      exit 0
    fi
    d="$(_extract "$book")"
    ncx="$(find "$d" -iname 'toc.ncx' 2>/dev/null | head -1)"
    src="$(grep -iB2 "$pat" "$ncx" 2>/dev/null | grep -oE 'src="[^"]+"' | head -1 | sed 's/src="//; s/".*//; s/#.*//')"
    [ -n "$src" ] || { echo "no TOC entry matches: $pat" >&2; exit 1; }
    f="$(find "$d" -name "$(basename "$src")" 2>/dev/null | head -1)"
    [ -n "$f" ] && _strip < "$f" || { echo "content file not found for: $src" >&2; exit 1; } ;;
  *) echo "usage: tome.sh {list | find <name> | toc <book> | search <book> <regex> | chapter <book> <toc-text>}" >&2; exit 2 ;;
esac
