#!/bin/sh
# Decide whether a commit needs a new kernel and boot image built.
#
# The kernel and the boot image only change if something that ends up in
# them changes. Prose, cards and GitHub furniture do not: they are
# checked by the two fast gates, and spending 24 minutes of a 4-vCPU
# box on a PNG helps nobody.
#
# Prints one line, KEY=VALUE, for the CI to append to its environment.
# Everything here fails OPEN: an unknown path, a missing git range or a
# shallow clone all answer "yes, build". The expensive mistake is
# shipping a stale boot.img to a phone, not rebuilding one needlessly.
#
# Usage: scripts/needs-kernel-build.sh <base-sha> <head-sha>
#        scripts/needs-kernel-build.sh --paths   (read paths on stdin)
set -u

# Paths that are pure documentation or presentation. Matched against the
# whole path with shell globs, so docs/** is every page under docs/.
# Anything not listed here counts as a kernel change: the list is a
# whitelist of things that provably cannot reach the image, not a
# blacklist of things that might.
#
# *.html is here on purpose: the cards live at the repository root, so a
# bare *.html is a card and nothing else - the kernel tree has no HTML
# in it. Leaving it out made a card render look like a kernel change.
is_doc() {
  case "$1" in
    docs/*|*.md|*.png|*.jpg|*.svg|*.html|LICENSE|COPYING|.gitignore|.gitattributes|.github/*)
      return 0 ;;
  esac
  return 1
}

decide_from_stdin() {
  _build=0
  _why=""
  while IFS= read -r _p || [ -n "$_p" ]; do
    # Strip the CR a CRLF pipe on a Windows checkout leaves behind, and
    # skip blank lines: an empty name is not a changed file.
    _p=${_p%$'\r'}
    [ -n "$_p" ] || continue
    if is_doc "$_p"; then
      continue
    fi
    _build=1
    _why="$_p"
    break
  done
  printf 'RUN_KERNEL_BUILD=%s\n' "$_build"
  if [ "$_build" = 1 ]; then
    printf 'BUILD_REASON=kernel sources changed: %s\n' "$_why"
  else
    printf 'BUILD_REASON=only documentation and cards changed\n'
  fi
}

if [ "${1:-}" = "--paths" ]; then
  decide_from_stdin
  exit 0
fi

BASE=${1:-}
HEAD=${2:-HEAD}

# No range to compare against (first push, shallow clone, missing API
# value): build. Guessing "no changes" here would be the one failure
# that reaches a phone.
if [ -z "$BASE" ] || ! git rev-parse --verify --quiet "$BASE" >/dev/null 2>&1; then
  printf 'RUN_KERNEL_BUILD=1\n'
  printf 'BUILD_REASON=no usable base commit (%s) - building anyway\n' "${BASE:-unset}"
  exit 0
fi

if ! git diff --name-only "$BASE" "$HEAD" 2>/dev/null | decide_from_stdin; then
  printf 'RUN_KERNEL_BUILD=1\n'
  printf 'BUILD_REASON=git diff failed - building anyway\n'
fi
