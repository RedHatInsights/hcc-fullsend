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
# - bare #123 or GH-123 would link to an issue of this repo: zero-width space before
#   the number.
# - owner/repo#N and owner/repo@sha go through redirect.github.com (as Renovate
#   does) so the fullsend issue gets no "mentioned this" entry; code spans holding
#   only references are unwrapped first, as GitHub links nothing in backticks.
# - a full URL of an issue, a pull request, a discussion or a commit goes through
#   redirect.github.com too: as bare text or as a link, it also adds that entry.
# - fenced code blocks are left as they are: they are meant to be copied. The fences are a
#   guess, and inline code is not skipped: code_as_written checks the result.
neutralize_references() {
  local repo='[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+'
  local one="${repo}(#[0-9]+|@[0-9a-f]{7,40})"
  local before='(^|[^][A-Za-z0-9_./-])'
  # The fences are a guess from the first characters of a line: has_references and
  # code_as_written check the result.
  sed -E \
    -e '/^ {0,3}(```|~~~)/,/^ {0,3}(```|~~~)/!{' \
    -e "s~\`(${one}((, |,? and | )${one})*)\`~\1~g" \
    -e "s~https?://(www\.)?github\.com/((${repo}|orgs/[A-Za-z0-9_.-]+)/(issues|pull|discussions|commit)/)~https://redirect.github.com/\2~gI" \
    -e 's/&(#0*64;|#[xX]0*40;|commat;)/\&amp;\1/g' \
    -e ':a' -e 's/(^|[^A-Za-z0-9_])@([A-Za-z0-9_-])/\1@\xe2\x80\x8b\2/' -e 'ta' \
    -e "s~${before}(${repo})#([0-9]+)~\1[\2#\3](https://redirect.github.com/\2/issues/\3)~g" \
    -e "s~${before}(${repo})@([0-9a-f]{7,40})\>~\1[\2@\3](https://redirect.github.com/\2/commit/\3)~g" \
    -e 's~(^|[^A-Za-z0-9_&;])#([0-9])~\1#\xe2\x80\x8b\2~g' \
    -e 's~(^|[^A-Za-z0-9_])(GH-)([0-9])~\1\2\xe2\x80\x8b\3~gI' \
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

# Prints the HTML that GitHub makes of the text on stdin, in a comment of this repository.
# Fails when GitHub could not be asked in two tries. GitHub's own renderer answers: only it
# knows what GitHub takes for a mention, for a link and for code.
render() {
  local request html try
  request=$(jq -Rs --arg repo "${REPO_FULL_NAME}" '{text: ., mode: "gfm", context: $repo}')
  for try in 1 2; do
    if html=$(gh api markdown --input - <<< "${request}"); then
      printf '%s\n' "${html}"
      return 0
    fi
    [[ "${try}" -eq 2 ]] || sleep 3
  done
  return 1
}

# Succeeds when the HTML on stdin holds a mention, or a link to an issue, a pull request or
# a discussion. A link to a commit is not counted: it notifies nobody and adds no entry.
has_references() {
  grep -qiE 'class="[^"]*(user-mention|team-mention|issue-link)|href="https?://(www\.)?github\.com/[^/"]+/[^/"]+/(issues|pull|discussions)/[0-9]'
}

# Succeeds when each line that GitHub shows as code, in the HTML on stdin, is in the text $1
# as it is. If not, neutralize_references changed code that it did not take for code, such
# as a code block inside a list item, or inline code.
# -I: Python does not load modules from the current directory, which holds agent output.
code_as_written() {
  python3 -I -c '
import html.parser, sys

class Code(html.parser.HTMLParser):
    """Collects the text inside <pre> and <code>, one element per line at least."""
    depth, text = 0, ""
    def handle_starttag(self, tag, attrs):
        self.depth += tag in ("pre", "code")
    def handle_endtag(self, tag):
        if tag in ("pre", "code") and self.depth:
            self.depth -= 1
            self.text += "\n"
    def handle_data(self, data):
        if self.depth:
            self.text += data

written = open(3, encoding="utf-8").read()
code = Code()
code.feed(sys.stdin.buffer.read().decode("utf-8"))
code.close()
sys.exit(not all(line in written for line in code.text.split("\n")))
' 3<<< "$1"
}

# The analysis keeps its formatting only when GitHub answers that the result holds no mention
# and no such link, and shows every line of code as the model wrote it. Otherwise it is posted
# as it came, in one code block: GitHub links nothing there, and a snippet is still copied as
# the model wrote it. The fence is longer than any run of backticks in the text, so that no
# line can close it.
RAW="${ANALYSIS}"
ANALYSIS=$(neutralize_references <<< "${RAW}")
why=''
if ! html=$(render <<< "${ANALYSIS}"); then
  why="GitHub could not check this analysis for mentions and references"
elif has_references <<< "${html}"; then
  why="GitHub would turn part of this analysis into a mention or a reference"
elif ! code_as_written "${RAW}" <<< "${html}"; then
  why="The code in this analysis would not stay as it was written"
fi
if [[ -n "${why}" ]]; then
  echo "Posting the analysis as plain text: ${why}."
  fence='```'
  while [[ "${RAW}" == *"${fence}"* ]]; do fence+='`'; done
  ANALYSIS="${why}, so it is shown as plain text."$'\n\n'"${fence}"$'\n'"${RAW}"$'\n'"${fence}"
fi

# A new comment per run, never an edit: the history stays. The header names the commit.
header="### Release analysis: fullsend ${FROM_REF} to ${TAG} for \`${MANIFEST}\` (commit ${HEAD_SHA:0:7})"
printf '%s\n\n%s\n' "${header}" "${ANALYSIS}" | gh pr comment "${PR_NUMBER}" --repo "${REPO_FULL_NAME}" --body-file -
