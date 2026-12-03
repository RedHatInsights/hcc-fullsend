#!/usr/bin/env bash
set -euo pipefail

# Output of the iteration that passed the schema.
RESULT_FILE="${FULLSEND_VALIDATED_ITERATION_DIR:?}/agent-result.json"
if [[ ! -f "${RESULT_FILE}" ]]; then
  echo "ERROR: agent-result.json not found"
  exit 1
fi

# Untrusted: the agent runs in a sandbox.
if ! jq empty "${RESULT_FILE}" 2>/dev/null; then
  echo "ERROR: agent-result.json is not valid JSON"
  exit 1
fi

STATUS=$(jq -r '.status // ""' "${RESULT_FILE}")
SUMMARY=$(jq -r '.summary // ""' "${RESULT_FILE}")
BODY=$(jq -r '.body // ""' "${RESULT_FILE}")
# Absolute path: `fullsend run` starts this script in its own run directory.
PAYLOAD="${GITHUB_WORKSPACE:?}/.fullsend/dispatch/event-payload.json"
if [[ ! -f "${PAYLOAD}" ]]; then
  echo "ERROR: event payload not found at ${PAYLOAD}"
  exit 1
fi
TAG=$(jq -r '.tag' "${PAYLOAD}")
FROM_REF=$(jq -r '.from_ref' "${PAYLOAD}")
MANIFEST=$(jq -r '.manifest' "${PAYLOAD}")
HEAD_SHA=$(jq -r '.head_sha' "${PAYLOAD}")
PR_NUMBER=$(jq -r '.pull_request.number' "${PAYLOAD}")

# The model output comes from untrusted release text: neutralize what would notify or link.
# - @mention: a zero-width space after @ (not after a letter, digit or _, which
#   keeps emails and `uses: x@ref`); the loop re-checks, as a match eats the next char.
# - &#64; &#x40; &commat; entities also mention: escape their &.
# - bare #123 would link to an issue of this repo: zero-width space after #.
# - owner/repo#N and owner/repo@sha go through redirect.github.com (as Renovate
#   does) so the fullsend issue gets no "mentioned this" entry; code spans holding
#   only references are unwrapped first, as GitHub links nothing in backticks.
# - fenced code blocks are left as they are: they are meant to be copied.
neutralize_references() {
  local repo='[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+'
  local one="${repo}(#[0-9]+|@[0-9a-f]{7,40})"
  local before='(^|[^][A-Za-z0-9_./-])'
  sed -E \
    -e '/^ {0,3}(```|~~~)/,/^ {0,3}(```|~~~)/!{' \
    -e "s~\`(${one}((, |,? and | )${one})*)\`~\1~g" \
    -e 's/&(#0*64;|#[xX]0*40;|commat;)/\&amp;\1/g' \
    -e ':a' -e 's/(^|[^A-Za-z0-9_])@([A-Za-z0-9_-])/\1@\xe2\x80\x8b\2/' -e 'ta' \
    -e "s~${before}(${repo})#([0-9]+)~\1[\2#\3](https://redirect.github.com/\2/issues/\3)~g" \
    -e "s~${before}(${repo})@([0-9a-f]{7,40})\>~\1[\2@\3](https://redirect.github.com/\2/commit/\3)~g" \
    -e 's~(^|[^A-Za-z0-9_&;])#([0-9])~\1#\xe2\x80\x8b\2~g' \
    -e '}'
}

case "${STATUS}" in
  ok)
    ANALYSIS="Nothing in the release notes requires a change in the manifest. ${SUMMARY}"
    # What was checked and dismissed, so a reviewer can spot a wrong dismissal.
    ANALYSIS+=$'\n\n'"${BODY}"
    ;;
  findings)
    ANALYSIS="${BODY}"
    ;;
  error)
    # The upgrade can cross several releases.
    notes="the notes of every release after \`${FROM_REF}\` up to \`${TAG}\`: https://github.com/fullsend-ai/fullsend/releases"
    ANALYSIS="**The automated release analysis failed** (${SUMMARY}). Read ${notes}"
    if [[ -n "${BODY}" ]]; then
      ANALYSIS+=$'\n\n'"What the analysis reported before it failed:"$'\n\n'"${BODY}"
    fi
    ;;
  *)
    shown="${STATUS//[$'\r\n']/ }"
    printf '%s\n' "ERROR: Unknown or missing status '${shown:0:40}'"
    exit 1
    ;;
esac

ANALYSIS=$(neutralize_references <<< "${ANALYSIS}")

# A new comment per run, never an edit: the history stays. The header names the commit.
header="### Release analysis: fullsend ${FROM_REF} to ${TAG} for \`${MANIFEST}\` (commit ${HEAD_SHA:0:7})"
printf '%s\n\n%s\n' "${header}" "${ANALYSIS}" | gh pr comment "${PR_NUMBER}" --repo "${REPO_FULL_NAME}" --body-file -
