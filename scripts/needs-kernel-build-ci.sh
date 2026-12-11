#!/bin/sh
# Publish the kernel-build decision where the setup config can read it.
#
# Why a check run and not an environment variable or an artifact:
# CircleCI decides a workflow's `when` at config compilation time, and
# the docs are explicit that a condition cannot read an environment
# variable. A setup workflow handing its answer to the continuation
# config is the supported route, and the answer has to travel between
# two compilations - so it goes in a GitHub check run, which is already
# authenticated in CI, tied to the commit, and readable with no setup.
#
# Reads KEY=VALUE lines as printed by scripts/needs-kernel-build.sh.
#   usage: needs-kernel-build-ci.sh ["RUN_KERNEL_BUILD=.. BUILD_REASON=.."]
#
# Never exits non-zero: a red plan-build would read as "do not build",
# and red here must not be able to hide a kernel change.
set -u

NAME=kernel-build-needed
DECISION=${1:-}
[ -n "$DECISION" ] || DECISION=$(cat)

get () { printf '%s\n' "$DECISION" | sed -n "s/^$1=//p" | tail -n 1; }
RUN=$(get RUN_KERNEL_BUILD)
REASON=$(get BUILD_REASON)
[ -n "$RUN" ] || RUN=1
[ -n "$REASON" ] || REASON="no decision produced; assuming the kernel changed"

echo "decision: RUN_KERNEL_BUILD=$RUN"
echo "reason:   $REASON"

if [ -z "${GITHUB_TOKEN:-}" ]; then
  echo "GITHUB_TOKEN is not set: no check run published, pipeline builds."
  exit 0
fi

if [ "$RUN" = 0 ]; then
  CONCLUSION=neutral
  SUMMARY="Kernel build skipped: $REASON"
else
  CONCLUSION=success
  SUMMARY="Kernel build required: $REASON"
fi

API=${GITHUB_API_URL:-https://api.github.com}
REPO=${CIRCLE_PROJECT_USERNAME}/${CIRCLE_PROJECT_REPONAME}
SHA=${CIRCLE_SHA1}
OUT=$(mktemp)

body=$(printf '{"name":"%s","head_sha":"%s","status":"completed","conclusion":"%s","output":{"title":"%s","summary":"%s"}}' \
  "$NAME" "$SHA" "$CONCLUSION" "$SUMMARY" "$REASON")

code=$(curl -sS -o "$OUT" -w '%{http_code}' -X POST "$API/repos/$REPO/check-runs" \
  -H "Authorization: Bearer $GITHUB_TOKEN" \
  -H 'Accept: application/vnd.github+json' \
  -H 'X-GitHub-Api-Version: 2022-11-28' -d "$body")
echo "check run: HTTP $code"

if [ "$code" != 201 ]; then
  # Already reported for this commit (a re-run): update it in place.
  id=$(curl -sS -H "Authorization: Bearer $GITHUB_TOKEN" \
        -H 'Accept: application/vnd.github+json' \
        "$API/repos/$REPO/commits/$SHA/check-runs?check_name=$NAME" \
       | sed -n 's/.*"id":[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
  if [ -n "${id:-}" ]; then
    code=$(curl -sS -o "$OUT" -w '%{http_code}' -X PATCH "$API/repos/$REPO/check-runs/$id" \
      -H "Authorization: Bearer $GITHUB_TOKEN" \
      -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' -d "$body")
    echo "check run update: HTTP $code"
  else
    echo "no existing check run found to update"
    head -c 400 "$OUT"; echo
  fi
fi
rm -f "$OUT"
exit 0