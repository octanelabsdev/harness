#!/usr/bin/env bash
# test_assess.sh — run the assess skill's own tests. Wired into tools/ci.sh.
# Needs Ruby 3.1+ (minitest ships with it). The printing tests skip when Chrome is not found.
set -uo pipefail
HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE/../skills/assess" || exit 1

if ! ruby -e 'exit(Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("3.1") ? 0 : 1)' 2>/dev/null; then
  echo "FAIL: the assess tests need Ruby 3.1 or newer; this is $(ruby -e 'print RUBY_VERSION' 2>/dev/null || echo 'no ruby')." >&2
  exit 1
fi

rc=0
for t in test/*/*_test.rb; do
  echo "· $t"
  ruby "$t" || rc=1
done
exit "$rc"
