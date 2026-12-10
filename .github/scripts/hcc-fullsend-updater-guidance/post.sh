#!/usr/bin/env bash
# Publishes the result of the hcc-fullsend-updater-guidance agent for one install pull request:
# one comment per head commit, or a short note when the agent gave no result.
#
# The result is data from a sandbox: it is read with jq and never run. Only a result that the
# validation script of the harness passed is published: that script leaves validated.sha256 next
# to output/, with the hash of the result and the pull request it is for. A result for another
# pull request fails the script. The comment is built here from the fields of the
# result. Its prose gets the same treatment as a release analysis (see
# .fullsend/scripts/post-hcc-fullsend-updater.sh): mentions and references are defused, GitHub is
# asked how it would render the comment, and the comment is posted as plain text when it would
# still hold a mention or a reference, or when its code would not stay as written.
#
# Nothing is posted when the pull request is closed, or when its head is no longer HEAD_SHA: a
# later Install run that takes the repository gives guidance for the new head.
#
# Env: GH_TOKEN (token for REPO), REPO, PR, HEAD_SHA and MANIFEST (from plan.sh, which checked
# them), ARTIFACT_DIR (the artifact of the agent's run, which may be missing), SOURCE_REPO (this
# repository), RUN_URL, GUIDANCE_MARKER (from the workflow: plan.sh reads it); optional
# DRY_RUN=true (prints the comment, posts nothing, and does not look at the pull request) and
# HARNESS_RESULT (the result of the harness job: `success` when every run of the agent passed).
# For tests: MAX_COMMENT.
set -euo pipefail

: "${GH_TOKEN:?}" "${REPO:?}" "${PR:?}" "${HEAD_SHA:?}" "${ARTIFACT_DIR:?}" "${SOURCE_REPO:?}" "${MANIFEST:?}" "${RUN_URL:?}" "${GUIDANCE_MARKER:?}"
DRY_RUN="${DRY_RUN:-false}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
# GitHub refuses comments over 65536 characters.
max_comment="${MAX_COMMENT:-65000}"

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT
header="### AI guidance for this pull request (commit \`${HEAD_SHA:0:7}\`)"
footer="<sub>From [this run](${RUN_URL}) of the Install workflow of \`${SOURCE_REPO}\`.</sub>"

# The pull request now: a comment on an old head or on a closed pull request helps nobody.
if [[ "${DRY_RUN}" != true ]]; then
  pr_json=$(gh api "repos/${REPO}/pulls/${PR}")
  if [[ "$(jq -r '.state' <<< "${pr_json}")" != open ]]; then
    echo "::notice::${REPO}#${PR} is closed: nothing is posted"
    exit 0
  fi
  if [[ "$(jq -r '.head.sha' <<< "${pr_json}")" != "${HEAD_SHA}" ]]; then
    echo "::notice::the head of ${REPO}#${PR} is no longer ${HEAD_SHA:0:7}: nothing is posted, and the next run takes the new head"
    exit 0
  fi
fi

# Posts the comment in file $1, or prints it in a dry run. $2 is what the summary says.
publish() {
  local url
  if [[ "${DRY_RUN}" == true ]]; then
    {
      printf '## %s for %s PR #%s, not posted\n\n' "$2" "${REPO}" "${PR}"
      cat "$1"
      printf '\n\n---\n\n'
    } >> "${summary}"
    cat "$1"
    return 0
  fi
  url=$(jq -Rs '{body: .}' "$1" | gh api "repos/${REPO}/issues/${PR}/comments" --input - --jq '.html_url')
  echo "- \`${REPO}\`: $2 on PR #${PR}: ${url}" >> "${summary}"
}

# Posts the note that there is no guidance for this commit, with the reason $1 in the log. The
# note carries the marker, so that the workflow does not try this commit again by itself.
no_guidance() {
  echo "::warning::no guidance for ${REPO}#${PR} at ${HEAD_SHA:0:7}: $1"
  printf '%s\n\n**The AI guidance could not be written for this commit.** The review guide still applies. [The run](%s) says what failed.\n\n<!-- %s%s failed -->\n' \
    "${header}" "${RUN_URL}" "${GUIDANCE_MARKER}" "${HEAD_SHA}" > "${work}/note.md"
  publish "${work}/note.md" "note that the guidance failed"
  exit 0
}

# --- The validated result ---
# The last iteration whose result has the hash that the validation script wrote. That script
# writes validated.sha256 in the folder of the iteration itself. A file of that name further
# down is not its work: the folders below an iteration, such as output/, come from the sandbox.
result='' made_for=''
if [[ -d "${ARTIFACT_DIR}" ]]; then
  while IFS= read -r mark; do
    candidate="$(dirname "${mark}")/output/agent-result.json"
    [[ -f "${candidate}" ]] || continue
    [[ "$(sha256sum "${candidate}" | cut -d ' ' -f 1)" == "$(head -c 64 "${mark}")" ]] || continue
    result="${candidate}" made_for=$(sed -n 2p "${mark}")
  done < <(find "${ARTIFACT_DIR}" -type f -path '*/iteration-*/validated.sha256' ! -path '*/iteration-*/*/validated.sha256' | sort -V)
fi
if [[ -z "${result}" ]]; then
  # When every run of the agent passed, each one left a validated result: this one was lost on
  # its way here, which is no failure of the agent. No note, so that the next run tries again.
  if [[ "${HARNESS_RESULT:-}" == success ]]; then
    echo "::error::every run of the agent passed, but ${ARTIFACT_DIR} holds no validated result for ${REPO}#${PR}: nothing is posted, and the next run tries again" >&2
    exit 1
  fi
  no_guidance "the run of the agent left no validated result"
fi
# The second line of validated.sha256: the pull request and the commit that the agent read.
if [[ "${made_for}" != "${REPO}#${PR}@${HEAD_SHA}" ]]; then
  echo "::error::the result in ${ARTIFACT_DIR} is for '${made_for}', not for ${REPO}#${PR}@${HEAD_SHA}: nothing is posted" >&2
  exit 1
fi

# The checks of the schema that the safety of the comment relies on. An HTML comment could pass
# for a marker, a line break in a field would start a new block, and a line number that is no
# number could change a link.
if ! jq -e '
    ([.. | strings] | all(test("<!--") | not))
    and ([paths(type == "string") as $p | select($p[-1] != "snippet") | getpath($p)] | all(test("[\r\n]") | not))
    and ([.. | objects | select(has("path")) | (.line | type) == "number"] | all)
  ' "${result}" > /dev/null 2>&1; then
  no_guidance "the result does not have the expected form"
fi

# --- Defuse the prose ---
# The model output comes from untrusted text: neutralize what would notify or link. The function
# below is the one of post-hcc-fullsend-updater.sh: keep equal. Here it runs on one field at a
# time, and never on a cited line or a snippet: those are shown as code.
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

# The prose fields, in a fixed order: every string but the cited lines and the snippets.
prose_paths='[paths(type == "string") | select(any(.[]; . == "evidence" or . == "snippet") | not) | select(.[0] != "status" and .[-1] != "where")]'
jq -r "${prose_paths}[] as \$p | getpath(\$p)" "${result}" \
  | while IFS= read -r field; do neutralize_references <<< "${field}"; done > "${work}/prose-neutral"
jq --rawfile lines "${work}/prose-neutral" "
  (\$lines | split(\"\n\")) as \$l
  | reduce (${prose_paths} | to_entries[]) as \$e (.; setpath(\$e.value; \$l[\$e.key]))" "${result}" > "${work}/neutral.json"

# --- Build the comment ---
# Prints the body of the comment for the result in file $1. $2 is `full`, or `short` to leave out
# the list of what was checked.
compose() {
  jq -r --arg repo "${REPO}" --arg sha "${HEAD_SHA}" --arg source "${SOURCE_REPO}" --arg manifest "${MANIFEST}" --arg mode "$2" '
    # The longest run of backticks in the text.
    def ticks: [match("`+"; "g").length] | max // 0;
    # Inline code, with a fence longer than any run of backticks in the text.
    def code: (sub("^\\s+"; "") | sub("\\s+$"; "")) as $s
      | ($s | ticks) as $n
      | ("`" * ($n + 1)) as $f
      | if $n > 0 then "\($f) \($s) \($f)" else "\($f)\($s)\($f)" end;
    def blob: "https://github.com/\($repo)/blob/\($sha)/\(.path | split("/") | map(@uri) | join("/"))#L\(.line)";
    def seen: [(.evidence // [])[] | "[\("\(.path):\(.line)" | code)](\(blob)): \(.text | code)"]
      | if length > 0 then "Seen in " + join("; ") + "." else empty end;
    def fenced: ("`" * ([ticks + 1, 3] | max)) as $f | "\($f)\n\(.)\n\($f)";
    # A title as the start of a list item: one full stop at its end.
    def lead: "**" + sub("[.:;,!?\\s]+$"; "") + ".**";
    # A list item: the title t, the text d, then the cited lines.
    def bullet(t; d): "- \(t | lead) \(d)" + ([seen] | map(" " + .) | join(""));
    def place: {
        "pull-request": "Push it as a commit to this pull request.",
        "manifest": "Change the manifest, not this pull request: [`\($manifest)`](https://github.com/\($source)/blob/HEAD/\($manifest)) in `\($source)`. Install writes the generated files again at each run.",
        "elsewhere": "This is outside the pull request."
      }[.] // "";
    (.before_merge | length) as $n
    | (if .status == "error" then "**The model could not finish its analysis.**"
       elif $n == 0 then "**Nothing found that needs a change before the merge.**"
       elif $n == 1 then "**1 thing to do before you merge.**"
       else "**\($n) things to do before you merge.**" end) as $headline
    | [
        "A model read this repository at that commit, with the diff of this pull request. It can be wrong: check each point against the lines it names. The review guide lists what the pull request changes.",
        $headline,
        "What the model did: \(.summary)",
        (if $n > 0 then "#### Before you merge" else empty end),
        (.before_merge | to_entries[] | (.key + 1) as $i | .value
          | "**\($i). \(.title)**",
            "\(.action) \(.where | place)",
            ((.snippet // empty) | fenced),
            "Why: \(.reason)",
            seen),
        (if (.after_merge | length) > 0 then "#### After the merge", ([.after_merge[] | bullet(.title; .detail)] | join("\n")) else empty end),
        (if $mode == "full" and (.checked | length) > 0 then
           "<details><summary>Checked, no change needed (\(.checked | length))</summary>",
           ([.checked[] | bullet(.what; .result)] | join("\n")),
           "</details>"
         else empty end),
        (if (.not_checked | length) > 0 then "#### Not checked", ([.not_checked[] | "- \(.)"] | join("\n")) else empty end)
      ] | join("\n\n")' "$1"
}

# Prints the HTML that GitHub makes of the text on stdin, in a comment of REPO. Fails when
# GitHub could not be asked in two tries. As in post-hcc-fullsend-updater.sh, where the
# repository is REPO_FULL_NAME: keep equal.
render() {
  local request html try
  request=$(jq -Rs --arg repo "${REPO}" '{text: ., mode: "gfm", context: $repo}')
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
# a discussion. As in post-hcc-fullsend-updater.sh: keep equal.
has_references() {
  grep -qiE 'class="[^"]*(user-mention|team-mention|issue-link)|href="https?://(www\.)?github\.com/[^/"]+/[^/"]+/(issues|pull|discussions)/[0-9]'
}

# Succeeds when each line that GitHub shows as code, in the HTML on stdin, is in the text $1
# as it is. As in post-hcc-fullsend-updater.sh: keep equal.
# -I: Python does not load modules from the current directory.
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

state="done"
[[ "$(jq -r '.status' "${result}")" == ok ]] || state="failed"
for mode in full short; do
  if ! raw=$(compose "${result}" "${mode}") || ! body=$(compose "${work}/neutral.json" "${mode}"); then
    no_guidance "the comment could not be built from the result"
  fi
  # The comment keeps its formatting only when GitHub answers that it holds no mention and no
  # such link, and shows every line of code as it was written. Otherwise it is posted as it
  # came, in one code block, with a fence longer than any run of backticks in it.
  why=''
  if ! html=$(render <<< "${body}"); then
    why="GitHub could not check this guidance for mentions and references"
  elif has_references <<< "${html}"; then
    why="GitHub would turn part of this guidance into a mention or a reference"
  elif ! code_as_written "${raw}" <<< "${html}"; then
    why="The code in this guidance would not stay as it was written"
  fi
  if [[ -n "${why}" ]]; then
    echo "Posting the guidance as plain text: ${why}."
    fence='```'
    while [[ "${raw}" == *"${fence}"* ]]; do fence+='`'; done
    body="${why}, so it is shown as plain text."$'\n\n'"${fence}"$'\n'"${raw}"$'\n'"${fence}"
  fi
  printf '%s\n\n%s\n\n%s\n\n<!-- %s%s %s -->\n' "${header}" "${body}" "${footer}" "${GUIDANCE_MARKER}" "${HEAD_SHA}" "${state}" > "${work}/comment.md"
  if [[ $(wc -m < "${work}/comment.md") -le ${max_comment} ]]; then
    publish "${work}/comment.md" "AI guidance"
    exit 0
  fi
done
no_guidance "the guidance is too long for a comment, even without the list of what was checked"
