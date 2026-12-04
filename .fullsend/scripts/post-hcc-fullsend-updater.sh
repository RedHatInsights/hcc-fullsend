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
PR_URL=$(jq -r '.pull_request.html_url' "${PAYLOAD}")
OPTION_COUNT=$(jq -r '(.new_options // []) | length' "${RESULT_FILE}")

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

# Each new option gets an issue, so that it is not lost once the pull request is merged.
# The issues carry this label, and one marker per fullsend reference of the option. An
# option is not filed again when an issue, open or closed, has one of its markers for
# this manifest: a new run of the analysis, or the next bump after a skipped release,
# finds the same options.
OPTION_LABEL="fullsend-option"
option_marker() {
  printf '<!-- hcc-fullsend-updater:option:%s:%s -->' "${MANIFEST}" "$1"
}

# Field $2 of option $1. The title is kept on one line.
option_field() {
  local value
  value=$(jq -r --argjson i "$1" --arg f "$2" '.new_options[$i][$f] // ""' "${RESULT_FILE}")
  [[ "$2" != title ]] || value="${value//[$'\r\n']/ }"
  printf '%s\n' "${value}"
}

# What names option $1, one per line: its references, or its title as a slug.
option_keys() {
  jq -r --argjson i "$1" '.new_options[$i]
    | if ((.references // []) | length) > 0 then .references | unique | .[]
      else "title-" + (.title | ascii_downcase | gsub("[^a-z0-9]+"; "-")) end' "${RESULT_FILE}"
}

# Sets ISSUE_URL to the issue of option $1: the one that already has one of its markers,
# or a new one. Leaves it empty when the issue cannot be opened: the comment still goes out.
option_issue() {
  local i="$1" key marker markers="" title body found
  ISSUE_URL=""
  while read -r key; do
    marker=$(option_marker "${key}")
    found=$(jq -r --arg m "${marker}" '[.[] | select(.body | contains($m))] | first | .url // ""' <<< "${EXISTING_ISSUES}")
    if [[ -n "${found}" ]]; then
      ISSUE_URL="${found}"
      return
    fi
    markers+="${marker}"$'\n'
  done < <(option_keys "${i}")

  title=$(option_field "${i}" title)
  body="The bump of \`${MANIFEST}\` to fullsend ${TAG} (${PR_URL}) brings an option that the manifest could use. It can be used once that pull request is merged."
  body+=$'\n\n'"$(option_field "${i}" body)"
  body+=$'\n\n'"A model wrote this from the release notes. Check the syntax in the [fullsend documentation](https://fullsend.sh) before you change the manifest."
  body+=$'\n\n'"Close this issue if the option is not wanted: it is not opened again."
  # The markers go in after: neutralize_references would rewrite the references in them.
  body="$(neutralize_references <<< "${body}")"$'\n\n'"${markers}"
  found=$(gh issue create --repo "${REPO_FULL_NAME}" --label "${OPTION_LABEL}" \
    --title "New fullsend option for ${MANIFEST##*/}: ${title:0:100}" --body-file - <<< "${body}" | tail -n 1) || found=""
  if [[ ! "${found}" =~ ^https://[^[:space:]]+/issues/[0-9]+$ ]]; then
    echo "::warning::could not open an issue for the new option '${title:0:100}'"
    return
  fi
  ISSUE_URL="${found}"
  # Seen by the next options of this run.
  EXISTING_ISSUES=$(jq -c --arg url "${ISSUE_URL}" --arg body "${body}" '. + [{url: $url, body: $body}]' <<< "${EXISTING_ISSUES}")
}

# Prints the body ($1) with the section ($2) before its collapsed part or its last part,
# or at the end. A line of a fenced code block is never taken for one of them.
insert_section() {
  if [[ -z "$1" ]]; then
    printf '%s\n' "$2"
    return
  fi
  SECTION="$2" awk '
    /^ ? ? ?(```|~~~)/ { fence = !fence }
    !fence && !done && (/^<details>/ || /^### Outside the manifest/) { print ENVIRON["SECTION"]; print ""; done = 1 }
    { print }
    END { if (!done) { print ""; print ENVIRON["SECTION"] } }
  ' <<< "$1"
}

if (( OPTION_COUNT > 0 )); then
  # No issue for an analysis that failed. None either when the past issues cannot be
  # read: without them, every option would be filed again.
  file_issues=false
  if [[ "${STATUS}" != error ]]; then
    # Fails when the label exists: that is fine.
    gh label create "${OPTION_LABEL}" --repo "${REPO_FULL_NAME}" --color 0969da \
      --description "A new fullsend option that a manifest could use" > /dev/null 2>&1 || true
    if EXISTING_ISSUES=$(gh issue list --repo "${REPO_FULL_NAME}" --state all --label "${OPTION_LABEL}" --limit 1000 --json url,body); then
      file_issues=true
    else
      echo "::warning::could not list the issues labeled ${OPTION_LABEL}: no issue is opened for the new options"
    fi
  fi

  options="### New options"
  for (( i = 0; i < OPTION_COUNT; i++ )); do
    options+=$'\n\n'"#### $(option_field "${i}" title)"$'\n\n'"$(option_field "${i}" body)"
    if [[ "${file_issues}" == true ]]; then
      option_issue "${i}"
      # A full URL: neutralize_references leaves it alone, and GitHub shows it as #N.
      options+=$'\n\n'"Issue: ${ISSUE_URL:-none, it could not be opened}"
    fi
  done
  BODY=$(insert_section "${BODY}" "${options}")
fi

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
