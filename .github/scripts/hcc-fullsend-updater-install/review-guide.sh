#!/usr/bin/env bash
# Posts a review guide on the pull request that `fullsend repos install` opened in REPO: what it
# changes and what to check before merging. The CLI's title and description stay as they are.
#
# The guide is built from the diff, without a model. It lists:
#   - the files that only move a fullsend pin, and the files that change more;
#   - for a workflow, the triggers and permissions that change;
#   - the diff of .fullsend/config.yaml, or a summary at a first install;
#   - the harness files that an enabled agent needs and that are missing;
#   - for an update, the "What will change" part of the release analysis, from the last bump pull
#     request of MANIFEST in this repository.
# A run posts nothing when an earlier comment for the same head already says as much.
#
# Env: REPO, TAG, MANIFEST, GH_TOKEN (token for REPO), APP_BOT (login of the install App), RUN_URL,
# UNMANAGED_OUTCOME (outcome of the update of the non-managed files, or `off`), SOURCE_REPO,
# SOURCE_SHA, SOURCE_TOKEN (read token for this repository), EVENT_NAME, ANALYSIS_BOT (login of the
# App that posts the release analysis), GUIDANCE (`true` when the AI guidance is on: the comment
# of a public repository then says that AI guidance follows, unless its commit has it already),
# GUIDANCE_MARKER (the marker that ends a guidance comment; needed when GUIDANCE is `true`).
# For tests: PRS (pull request numbers, comma-separated) skips the search, and DRY_RUN=true prints
# the comment instead of posting it.
set -euo pipefail

: "${REPO:?}" "${TAG:?}" "${MANIFEST:?}" "${APP_BOT:?}"
RUN_URL="${RUN_URL:-}"
UNMANAGED_OUTCOME="${UNMANAGED_OUTCOME:-off}"
SOURCE_REPO="${SOURCE_REPO:-}" SOURCE_SHA="${SOURCE_SHA:-}" SOURCE_TOKEN="${SOURCE_TOKEN:-}"
EVENT_NAME="${EVENT_NAME:-}" ANALYSIS_BOT="${ANALYSIS_BOT:-}"
GUIDANCE="${GUIDANCE:-}"
DRY_RUN="${DRY_RUN:-false}"
source_repo="${SOURCE_REPO:-RedHatInsights/hcc-fullsend}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
server="https://github.com"
marker="hcc-fullsend-updater:review-guide:head="
# GitHub refuses comments over 65536 characters.
max_part=15000
max_comment=65000

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

# Calls this repository with its own token.
src_gh() { GH_TOKEN="${SOURCE_TOKEN}" gh "$@"; }

# Writes file $2 of REPO at commit $1 to $3. Returns 1 if the file is missing, and stops on any
# other error. Files are cached: several steps read the same ones.
fetch_file() {
  local url_path cache="${work}/cache/$1/$2" missing="${work}/missing/$1/$2"
  [[ ! -f "${missing}" ]] || { : > "$3"; return 1; }
  [[ ! -f "${cache}" ]] || { cp "${cache}" "$3"; return 0; }
  mkdir -p "$(dirname "${cache}")" "$(dirname "${missing}")"
  url_path=$(jq -rn --arg p "$2" '$p | split("/") | map(@uri) | join("/")')
  if gh api -H 'Accept: application/vnd.github.raw' "repos/${REPO}/contents/${url_path}?ref=$1" > "${cache}" 2> "${work}/fetch.err"; then
    cp "${cache}" "$3"
    return 0
  elif grep -q 'HTTP 404' "${work}/fetch.err"; then
    # gh writes the error body to stdout.
    rm -f "${cache}"
    : > "${missing}"
    : > "$3"
    return 1
  fi
  echo "::error::cannot read $2 of ${REPO} at $1: $(cat "${work}/fetch.err")" >&2
  exit 1
}

# Prints the commit of branch $1 of REPO. Returns 1 if the branch is missing, and 2 on other errors
# (it runs in $(...), so it cannot exit).
branch_sha() {
  if gh api "repos/${REPO}/git/ref/heads/$1" --jq '.object.sha' 2> "${work}/ref.err"; then
    return 0
  elif grep -q 'HTTP 404' "${work}/ref.err"; then
    return 1
  fi
  echo "::error::cannot read the branch $1 of ${REPO}: $(cat "${work}/ref.err")" >&2
  return 2
}

# Returns 0 if GitHub renders the markdown on stdin with a mention, or a link to an issue, a pull
# request or a discussion; 1 if not; 2 if GitHub cannot be asked. Same test as
# .fullsend/scripts/post-hcc-fullsend-updater.sh.
has_references() {
  local html
  if ! html=$(jq -Rs --arg repo "${REPO}" '{text: ., mode: "gfm", context: $repo}' | gh api markdown --input - 2> /dev/null); then
    return 2
  fi
  grep -qiE 'class="[^"]*(user-mention|team-mention|issue-link)|href="https?://(www\.)?github\.com/[^/"]+/[^/"]+/(issues|pull|discussions)/[0-9]' <<< "${html}"
}

# File $1 with its fullsend pins blanked, to tell a pin move from a real change. A pin is a hash or
# a `# vX.Y.Z` tag on a line that names fullsend-ai/, or the `version:` of the fullsend action.
normalize() {
  sed -E '/fullsend-ai\//{
    s/[0-9a-f]{64}|[0-9a-f]{40}/<hash>/g
    s/# v[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?/# <tag>/g
  }' "$1" | action_versions blank -
}

# The `version:` of each fullsend action step in file $2. Mode $1 `blank` prints the file with
# them as `<tag>`; mode `list` prints only them.
action_versions() {
  awk -v mode="$1" '
    /uses: fullsend-ai\/fullsend@/ { inact = 1; if (mode == "blank") print; next }
    inact && /^[[:space:]]*-[[:space:]]/ { inact = 0 }
    inact && /^[[:space:]]+version:[[:space:]]+/ {
      inact = 0
      if (mode == "list") { print "version: " $2; next }
      if ($2 ~ /^v[0-9]/) sub(/v[0-9][^ ]*[[:space:]]*$/, "<tag>")
    }
    mode == "blank" { print }' "$2"
}

# The fullsend release of a shim workflow: its first `# vX.Y.Z` tag, as the CLI reads it.
version_of() { grep -oE '# v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?' "$1" | head -n 1 | cut -c3- || true; }

# Lines that pin fullsend, as in update-unmanaged.sh, and the commit of TAG (read once).
pin_re='uses: fullsend-ai/fullsend(/[^@ ]+)?@'
tag_sha=''
read_tag_sha() {
  [[ -z "${tag_sha}" ]] || return 0
  tag_sha=$(gh api "repos/fullsend-ai/fullsend/commits/${TAG}" --jq '.sha')
  [[ "${tag_sha}" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::no commit for ${TAG} in fullsend-ai/fullsend" >&2; exit 1; }
}

# Pins in file $1 that are not TAG, as `a`, `b`. Checks the commit and the `# vX.Y.Z` tag of
# `uses: fullsend-ai/fullsend…@` lines, and the `version:` of the fullsend action. Other
# fullsend-ai/ lines and digests are not checked. Call read_tag_sha first.
wrong_pins() {
  {
    grep -oE "${pin_re}[0-9a-f]{40}" "$1" | grep -oE '[0-9a-f]{40}$' | grep -vx "${tag_sha}" | cut -c1-7 | sed 's/^/commit /' || :
    grep -E "${pin_re}" "$1" | grep -oE '# v[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?' | cut -c3- | grep -vxF "${TAG}" || :
    action_versions list "$1" | grep -vxF "version: ${TAG}" || :
  } | sort -u | as_list
}

# Converts YAML file $1 to JSON file $2. On error, warns, removes $2 and returns 1.
as_json() {
  if yq -o=json '.' "$1" > "$2" 2> "${work}/yq.err"; then
    return 0
  fi
  rm -f "$2"
  echo "::warning::a file of the pull request is not valid YAML: $(head -c 500 "${work}/yq.err")" >&2
  return 1
}

# The helpers below take the JSON from as_json. A missing file means the YAML was invalid.

# Events that start workflow $1, one per line.
triggers_of() {
  [[ -f "$1" ]] || { echo "unknown: not valid YAML"; return 0; }
  jq -r '.on | if type == "string" then [.] elif type == "array" then . elif type == "object" then keys else [] end | .[]' "$1" | sort
}

# Events in both workflows $1 and $2 whose filters differ (types, branches, paths, cron), as
# `a`, `b`.
filters_changed() {
  [[ -f "$1" && -f "$2" ]] || return 0
  jq -rn --slurpfile a "$1" --slurpfile b "$2" '
    def on: .on | if type == "object" then .
      elif type == "array" then map({(.): null}) | add // {}
      elif type == "string" then {(.): null} else {} end;
    ($a[0] | on) as $o | ($b[0] | on) as $n
    | [$o | keys[] | select(. as $k | $n | has($k)) | select($o[.] != $n[.]) | "`\(.)`"] | join(", ")'
}

# Permissions of workflow $1, then of each job that sets its own. Mode $2 `lines`: one per line,
# to compare. Mode `line`: one line grouped by access, such as "job `x`: write actions, contents".
permissions_of() {
  [[ -f "$1" ]] || { echo "unknown: not valid YAML"; return 0; }
  jq -r --arg mode "$2" '
    def show(where):
      if . == null then empty
      elif type == "string" then "\(where): \(.)"
      elif type == "object" and length == 0 then "\(where): none"
      elif $mode == "line" then "\(where): " + (to_entries | group_by(.value)
        | map(.[0].value + " " + (map(.key) | join(", "))) | join("; "))
      else to_entries[] | "\(where): \(.key): \(.value)" end;
    [(if .permissions == null then "workflow: not set, so the repository default"
      else .permissions | show("workflow") end),
     ((.jobs // {}) | to_entries[] | .key as $j | .value.permissions
      | show(if $mode == "line" then "job `\($j)`" else "job \($j)" end))]
    | if $mode == "line" then join(". ") else .[] end' "$1" | sort
}

# Lines on stdin as `a`, `b`.
as_list() { jq -Rrs 'split("\n") | map(select(. != "") | "`\(.)`") | join(", ")'; }

# Lines of $1 that $2 lacks, as `a`, `b`.
only_in() { comm -23 "$1" "$2" | as_list; }

# fullsend's name for an agent entry: its name, else its file name without extension.
aname_def='def aname: if (.name // "") != "" then .name else .source // "" | sub("#[^#]*$"; "") | split("/") | last | sub("\\.[^.]*$"; "") end;'

# Text $1 in a code block of language $2, with a fence longer than any backticks in the text.
fenced() {
  local fence='```'
  while [[ "$1" == *"${fence}"* ]]; do fence+='`'; done
  printf '%s%s\n%s\n%s\n' "${fence}" "$2" "$1" "${fence}"
}

# At most max_part characters of file $1, with a note when it is cut.
cut_to_size() {
  if [[ $(wc -c < "$1") -gt ${max_part} ]]; then
    head -c "${max_part}" "$1" | iconv -c -f UTF-8 -t UTF-8 || true
    printf '\n… (cut: see the files of this pull request)'
  else
    cat "$1"
  fi
}

# A file name for markdown: no backtick, no table separator.
shown() { printf '`%s`' "$(tr '`|' "'/" <<< "$1")"; }

# Prints $2 if count $1 is 1, else $3.
plural() { if [[ "$1" -eq 1 ]]; then printf '%s' "$2"; else printf '%s' "$3"; fi; }

# --- The release analysis ----------------------------------------------------------------------
# Sets analysis_url, analysis_from and analysis (the part to quote), or only bump_line when the
# last bump pull request has no analysis. Runs once, for the first pull request that updates
# fullsend.
bump_line='' analysis_url='' analysis_from='' analysis='' analysis_read=false
read_analysis() {
  analysis_read=true
  [[ -n "${SOURCE_REPO}" && -n "${SOURCE_SHA}" && -n "${SOURCE_TOKEN}" ]] || return 0
  # The analysis is on the last merged bump pull request that changed the manifest, whatever
  # started this run.
  local commits commit bump='' bump_number bump_head found rc
  if ! commits=$(src_gh api "repos/${SOURCE_REPO}/commits?sha=${SOURCE_SHA}&path=${MANIFEST}&per_page=30" --jq '.[].sha'); then
    echo "::warning::cannot list the commits of ${MANIFEST}: the comment has no release analysis"
    return 0
  fi
  while read -r commit; do
    [[ -n "${commit}" ]] || continue
    if ! bump=$(src_gh api "repos/${SOURCE_REPO}/commits/${commit}/pulls" \
        | jq -r '[.[] | select(.merged_at != null and (.head.ref | startswith("fullsend/manifests-bump-")))][0] // empty
                 | "\(.number)\t\(.html_url)\t\(.head.sha)"'); then
      echo "::warning::cannot find the pull request of ${commit}: the comment has no release analysis"
      return 0
    fi
    [[ -z "${bump}" ]] || break
  done <<< "${commits}"
  [[ -n "${bump}" ]] || return 0
  IFS=$'\t' read -r bump_number bump_line bump_head <<< "${bump}"
  if [[ -z "${ANALYSIS_BOT}" ]]; then
    echo "::warning::ANALYSIS_BOT is not set: the comment has no release analysis"
    return 0
  fi
  # Match the header that post-hcc-fullsend-updater.sh writes. Read only the App's comments:
  # anyone can comment on a public pull request.
  if ! found=$(src_gh api --paginate "repos/${SOURCE_REPO}/issues/${bump_number}/comments" \
      | jq -s -c --arg bot "${ANALYSIS_BOT}" --arg m "${MANIFEST}" --arg tag "${TAG}" --arg head "${bump_head:0:7}" '
          [.[][] | select(.user.login == $bot)
           | select(.body | split("\n")[0]
               | startswith("### Release analysis: fullsend ")
                 and endswith(" to " + $tag + " for `" + $m + "` (commit " + $head + ")"))]
          | last // empty'); then
    echo "::warning::cannot read the comments of ${SOURCE_REPO}#${bump_number}: the comment has no release analysis"
    return 0
  fi
  [[ -n "${found}" ]] || return 0
  analysis_url=$(jq -r '.html_url' <<< "${found}")
  jq -r '.body' <<< "${found}" > "${work}/analysis-comment.md"
  analysis_from=$(head -n 1 "${work}/analysis-comment.md" | cut -d ' ' -f 5 | tr -d '`')
  # A failed analysis, or one posted as plain text, is only linked.
  if sed -n '3p' "${work}/analysis-comment.md" \
      | grep -qE '^\*\*The automated release analysis failed\*\*|, so it is shown as plain text\.$'; then
    echo "::warning::the release analysis failed or was posted as plain text: the comment only links it"
    return 0
  fi
  # Keep only "What will change": the other parts are for the manifest owners. A code block in it
  # exits with 3 and the analysis is only linked, so nothing after the block is dropped silently.
  rc=0
  awk '
    /^ ? ? ?(```|~~~)/ { if (keep) exit 3; fence = !fence; next }
    fence { next }
    /^### What will change[[:space:]]*$/ { keep = 1; next }
    keep && (/^### / || /^<details>/) { exit }
    keep && !started && /^[[:space:]]*$/ { next }
    keep { started = 1; print }' "${work}/analysis-comment.md" > "${work}/analysis.md" || rc=$?
  if [[ ${rc} -eq 3 ]]; then
    echo "::warning::the release analysis has a code block in what will change: the comment only links it"
    return 0
  elif [[ ${rc} -ne 0 ]]; then
    echo "::error::cannot read the release analysis" >&2
    exit 1
  fi
  grep -q '[^[:space:]]' "${work}/analysis.md" || return 0
  # Link a part that is too long, instead of cutting it. Check the part again on its own: out of
  # context, GitHub can render text as a link, such as a reference-style link defined elsewhere.
  if [[ $(wc -c < "${work}/analysis.md") -gt ${max_part} ]]; then
    echo "::warning::the release analysis is too long to quote: the comment only links it"
    return 0
  fi
  rc=0
  has_references < "${work}/analysis.md" || rc=$?
  case "${rc}" in
    0) echo "::warning::GitHub would make a mention or a reference of the release analysis: the comment only links it" ;;
    1) analysis=$(cat "${work}/analysis.md") ;;
    *) echo "::warning::GitHub could not render the release analysis: the comment only links it" ;;
  esac
}

# State of the non-managed files: complete (updated), incomplete (the update failed or did not
# run), or unchecked (the update was off).
case "${UNMANAGED_OUTCOME}" in
  success) state=complete ;;
  off) state=unchecked ;;
  *) state=incomplete ;;
esac

# --- The pull requests to comment on -----------------------------------------------------------
if [[ -n "${PRS:-}" ]]; then
  mapfile -t prs < <(tr ',' '\n' <<< "${PRS}")
else
  # The CLI's branches: a bump, or a first install and other changes. Skip forks, which can use the
  # same branch names.
  prs=()
  for branch in "fullsend/bump-${TAG}" fullsend/scaffold-install; do
    list=$(gh api "repos/${REPO}/pulls?head=${REPO%%/*}:${branch}&state=open")
    while read -r n; do
      [[ -n "${n}" ]] && prs+=("${n}")
    done <<< "$(jq -r --arg bot "${APP_BOT}" \
      '.[] | select(.user.login == $bot and .head.repo.id == .base.repo.id) | .number' <<< "${list}")"
  done
fi
if [[ ${#prs[@]} -eq 0 ]]; then
  echo "- \`${REPO}\`: no install pull request to comment on" >> "${summary}"
  exit 0
fi

# The pull request merged here, for the link.
merged_line=''
if [[ "${EVENT_NAME}" == push && -n "${SOURCE_REPO}" && -n "${SOURCE_SHA}" && -n "${SOURCE_TOKEN}" ]]; then
  if ! merged_line=$(src_gh api "repos/${SOURCE_REPO}/commits/${SOURCE_SHA}/pulls" \
      | jq -r '[.[] | select(.merged_at != null)][0].html_url // empty'); then
    merged_line=''
    echo "::warning::cannot find the pull request of ${SOURCE_SHA}: the comment does not link it"
  fi
fi

# --- The comment ---
# The comment for the current pull request. $1 is `full`, or `short` to leave out the whole
# config file and the analysis when the comment is too long.
compose() {
  local source_link="${server}/${source_repo}" pins=${#pin_rows[@]} subject verb
  printf '%s\n' "${this_marker}"
  printf 'The description above was written by the fullsend CLI. This comment adds what a reviewer needs: what this pull request changes, and what to check before merging. It describes commit %s.\n\n' "${head_sha:0:7}"
  printf '%s\n\n' "${headline}"
  printf 'It comes from [`%s`](%s/blob/%s/%s) in [%s](%s)' "${MANIFEST}" "${source_link}" "${SOURCE_SHA:-main}" "${MANIFEST}" "${source_repo}" "${source_link}"
  [[ -z "${merged_line}" ]] || printf ', changed by %s' "${merged_line}"
  printf '.'
  [[ -z "${RUN_URL}" ]] || printf ' [Install run](%s).' "${RUN_URL}"
  printf '\n\n### Before you merge\n\n'
  if [[ "${state}" == incomplete ]]; then
    printf -- '- **Wait: this pull request may be incomplete.** The update of the fullsend files that install does not manage failed or did not run. Run the Install workflow of %s again for this repository.\n' "${source_repo}"
  elif [[ "${state}" == unchecked ]]; then
    printf -- '- **Check the fullsend files that install does not manage.** This run had `update_unmanaged` off, so it did not update them: the pins of fullsend in hand-written workflows, and the base of local agent harnesses. Check that they pin `%s`.\n' "${to}"
  fi
  [[ ${#missing[@]} -eq 0 ]] || printf '%s\n' "${missing[@]}"
  # The AI guidance reads public repositories only, and comments once per head commit.
  if [[ "${GUIDANCE}" == true && "${guided}" == false && "$(jq -r '.base.repo.private' <<< "${pr_json}")" == false ]]; then
    printf -- '- **Wait for the AI guidance.** A second comment follows later in this run: a model reads this repository at this commit, and says whether something should change before the merge.\n'
  fi
  if [[ ${#look[@]} -gt 0 && "${all_new}" == true && ${pins} -eq 0 ]]; then
    printf -- '- **Every file is new:** check the triggers and permissions of the workflows in **Files**.\n'
  elif [[ ${#look[@]} -gt 0 ]]; then
    printf -- '- **Look at %s**: %s more than a pin. **Files** below says how.\n' \
      "$(printf '%s, ' "${look[@]}" | sed 's/, $//')" "$(plural ${#look[@]} 'it changes' 'they change')"
  fi
  if [[ "${quoted}" == analysis && "$1" == full ]]; then
    printf -- '- **Read what the new release changes**, below. It comes from the [release analysis](%s) of the manifest.\n' "${analysis_url}"
  elif [[ "${quoted}" != no-analysis ]]; then
    printf -- '- **Read the [release analysis](%s)** of the manifest: what the new release changes.\n' "${analysis_url}"
  elif [[ "${update}" == true && -n "${bump_line}" ]]; then
    printf -- '- **Read the release notes.** When this comment was written, %s, the last bump of the manifest, had no release analysis of its merged commit for `%s`.\n' "${bump_line}" "${TAG}"
  elif [[ "${update}" == true ]]; then
    printf -- '- **Read the release notes:** no release analysis was found for this update.\n'
  fi
  if [[ ${pins} -gt 0 ]]; then
    if [[ ${#look[@]} -eq 0 ]]; then
      subject=$(plural "${pins}" 'The file' 'Every file') verb=moves
    else
      subject=$(plural "${pins}" 'The other file' "The ${pins} other files") verb=$(plural "${pins}" moves move)
    fi
    printf -- '- %s only %s a fullsend pin: a commit SHA, a release tag or an image digest.\n' "${subject}" "${verb}"
  fi
  printf '\n### What the merge does\n\n%s\n' "${merge_effect}"
  printf -- '- The `FULLSEND_*` variables and secrets of this repository do not wait for the merge: install has already written them.\n'
  printf -- '- To change this setup, change the manifest, not this pull request. Install writes the files marked "managed by fullsend" again at each run.\n'
  printf '\n### Files\n\n| File | Change |\n|---|---|\n'
  [[ ${#rows[@]} -eq 0 ]] || printf '%s\n' "${rows[@]}"
  [[ ${#pin_rows[@]} -eq 0 ]] || printf '%s\n' "${pin_rows[@]}"
  if [[ -n "${config_head}" ]]; then
    printf '\n%s\n\n%s\n' "${config_head}" "${config_body}"
    [[ -z "${config_whole}" || "$1" != full ]] || printf '\n%s\n' "${config_whole}"
  fi
  if [[ "${quoted}" == analysis && "$1" == full ]]; then
    printf '\n### What the new release changes\n\nFrom the [release analysis](%s) of fullsend `%s` to `%s`, written by a model for the owners of the manifest. It covers every repository of the manifest, not this one only.\n\n%s\n' "${analysis_url}" "${analysis_from}" "${TAG}" "${analysis}"
  fi
}

for pr in "${prs[@]}"; do
  [[ "${pr}" =~ ^[1-9][0-9]*$ ]] || { echo "::error::not a pull request number: ${pr}" >&2; exit 1; }
  pr_json=$(gh api "repos/${REPO}/pulls/${pr}")
  base_sha=$(jq -r '.base.sha' <<< "${pr_json}")
  # Read the head from the branch: the pull request's head lags a moment behind a push. A merged
  # pull request may have no branch.
  head_sha=$(jq -r '.head.sha' <<< "${pr_json}")
  if ref_sha=$(branch_sha "$(jq -r '.head.ref' <<< "${pr_json}")"); then
    head_sha="${ref_sha}"
  elif [[ $? -ne 1 ]]; then
    exit 1
  fi
  [[ "${head_sha}" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || { echo "::error::not a commit: ${head_sha}" >&2; exit 1; }
  gh api --paginate "repos/${REPO}/compare/${base_sha}...${head_sha}" > "${work}/compare.json"
  merge_base=$(jq -rs '.[0].merge_base_commit.sha' "${work}/compare.json")

  # --- The fullsend release, before and after ---
  from='' to=''
  fetch_file "${merge_base}" .github/workflows/fullsend.yaml "${work}/shim-old" && from=$(version_of "${work}/shim-old")
  fetch_file "${head_sha}" .github/workflows/fullsend.yaml "${work}/shim-new" && to=$(version_of "${work}/shim-new")
  to="${to:-${TAG}}"
  # The analysis applies to updates only: none, linked, or quoted (`analysis`).
  update=false
  [[ -z "${from}" || "${from}" == "${to}" ]] || update=true
  [[ "${update}" == false || "${analysis_read}" == true ]] || read_analysis
  quoted=no-analysis
  if [[ "${update}" == true && -n "${analysis_url}" ]]; then
    quoted=linked
    [[ -z "${analysis}" ]] || quoted=analysis
  fi
  this_marker="<!-- ${marker}${head_sha} ${state} ${quoted} -->"

  # Skip if an earlier comment for this head has the same state (or `complete` when this run is
  # `unchecked`) and shows at least as much of the analysis.
  if [[ "${DRY_RUN}" != true ]]; then
    seen=$(gh api --paginate "repos/${REPO}/issues/${pr}/comments" \
      | jq -s --arg bot "${APP_BOT}" --arg re "<!-- ${marker}(?<h>[0-9a-f]+) (?<s>[a-z]+) (?<a>[a-z-]+) -->" \
          --arg h "${head_sha}" --arg s "${state}" --arg a "${quoted}" '
        def rank: {"no-analysis": 0, "linked": 1, "analysis": 2}[.] // 0;
        [.[][] | select(.user.login == $bot) | .body | capture($re)? | select(.h == $h)
         | select(.s == $s or ($s == "unchecked" and .s == "complete"))
         | select((.a | rank) >= ($a | rank))] | length')
    if [[ "${seen}" -gt 0 ]]; then
      echo "- \`${REPO}\`: PR #${pr} already has a review guide for ${head_sha:0:7} (${state}, ${quoted})" >> "${summary}"
      continue
    fi
  fi

  # Whether the AI guidance has already commented on this head commit, as plan.sh reads it.
  guided=false
  if [[ "${GUIDANCE}" == true ]]; then
    guided=$(gh api --paginate "repos/${REPO}/issues/${pr}/comments" \
      | jq -s --arg bot "${APP_BOT}" --arg re "(^|\n)<!-- ${GUIDANCE_MARKER}${head_sha} [a-z]+ -->\\s*\$" \
          '[.[][] | select(.user.login == $bot) | select(.body | test($re))] | length > 0')
  fi

  # The default branch now: a file there survives the merge, even if this branch lacks it.
  base_ref=$(jq -r '.base.ref' <<< "${pr_json}")
  base_now=$(branch_sha "${base_ref}") || { [[ $? -ne 1 ]] || echo "::error::no branch ${base_ref} in ${REPO}" >&2; exit 1; }
  [[ "${base_now}" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || { echo "::error::not a commit: ${base_now}" >&2; exit 1; }
  jq -rs '.[].files[]? | [.status, .filename, (.previous_filename // .filename)] | @tsv' "${work}/compare.json" > "${work}/files"

  # --- What each file changes ---
  look=()      # files to look at
  all_new=true # whether every file to look at is new
  rows=()      # table rows, files to look at first
  pin_rows=()  # table rows of files that only move pins
  config_head='' config_body='' config_whole=''
  i=0
  while IFS=$'\t' read -r status path old_path; do
    i=$((i + 1))
    old="${work}/old-${i}" new="${work}/new-${i}"
    : > "${old}"
    : > "${new}"
    [[ "${status}" == added ]] || fetch_file "${merge_base}" "${old_path}" "${old}" || :
    [[ "${status}" == removed ]] || fetch_file "${head_sha}" "${path}" "${new}" || :
    name=$(shown "${path}")
    is_workflow=false
    [[ "${path}" =~ ^\.github/workflows/[^/]+\.ya?ml$ ]] && is_workflow=true

    case "${status}" in
      removed)
        what="Removed."
        ;;
      added)
        what="New file."
        if [[ "${is_workflow}" == true ]]; then
          as_json "${new}" "${new}.json" || :
          what="New workflow. Starts on: $(triggers_of "${new}.json" | as_list)."
          what+=" Permissions: $(permissions_of "${new}.json" line)."
        fi
        ;;
      *)
        prefix=''
        [[ "${status}" != renamed ]] || prefix="Renamed from $(shown "${old_path}"). "
        if cmp -s "${old}" "${new}"; then
          # Same content: a rename, or a change of the file mode.
          if [[ "${status}" == renamed ]]; then what="${prefix}Same content."; else what="Same content: only the file mode changes."; fi
        elif cmp -s <(normalize "${old}") <(normalize "${new}"); then
          read_tag_sha
          wrong=$(wrong_pins "${new}")
          if [[ -n "${wrong}" ]]; then
            what="${prefix}Only fullsend pins move, but not all to \`${TAG}\`: ${wrong}."
          elif [[ "${status}" != renamed ]]; then
            pin_rows+=("| ${name} | Only fullsend pins move. |")
            continue
          else
            what="${prefix}Only fullsend pins move."
          fi
        else
          what="${prefix}Changed beyond the pins."
          if [[ "${is_workflow}" == true ]]; then
            as_json "${old}" "${old}.json" || :
            as_json "${new}" "${new}.json" || :
            triggers_of "${old}.json" > "${work}/t-old"
            triggers_of "${new}.json" > "${work}/t-new"
            permissions_of "${old}.json" lines > "${work}/p-old"
            permissions_of "${new}.json" lines > "${work}/p-new"
            added_t=$(only_in "${work}/t-new" "${work}/t-old")
            removed_t=$(only_in "${work}/t-old" "${work}/t-new")
            added_p=$(only_in "${work}/p-new" "${work}/p-old")
            removed_p=$(only_in "${work}/p-old" "${work}/p-new")
            filters=$(filters_changed "${old}.json" "${new}.json")
            [[ -z "${added_t}" ]] || what+=" New triggers: ${added_t}."
            [[ -z "${removed_t}" ]] || what+=" Removed triggers: ${removed_t}."
            [[ -z "${filters}" ]] || what+=" Triggers with other filters: ${filters}."
            [[ -z "${added_p}" ]] || what+=" New permissions: ${added_p}."
            [[ -z "${removed_p}" ]] || what+=" Removed permissions: ${removed_p}."
            if [[ -z "${added_t}${removed_t}${filters}${added_p}${removed_p}" ]]; then
              what+=" Triggers and permissions are the same."
            fi
          fi
        fi
        ;;
    esac

    if [[ "${path}" == .fullsend/config.yaml ]]; then
      if [[ "${status}" == added ]]; then
        what+=" See **Configuration** below."
        config_head="### Configuration"
        if as_json "${new}" "${work}/config.json"; then
          config_body=$(jq -r "${aname_def}"'
            def agents: map("`\(aname)`" + (if .model then " (\(.model))" else "" end)) | join(", ");
            "- **Agents:** " + ((.agents // []) | map(select(.enabled != false)) | agents),
            ((.agents // []) | map(select(.enabled == false)) | if length > 0 then "- **Agents turned off:** " + agents else empty end),
            "- **Roles:** " + ((.roles // []) | map("`\(.)`") | join(", ")),
            "- **Runtime:** `\(.runtime // "default")`",
            (if .tracker.jira.poll.enabled == true
              then "- **Jira polling:** on, project `\(.tracker.jira.project)`, query `\(.tracker.jira.poll.query)`"
              else empty end)' "${work}/config.json")
        else
          config_body="The file is not valid YAML."
        fi
        config_whole="<details><summary>The whole file</summary>"$'\n\n'"$(fenced "$(cut_to_size "${new}")" yaml)"$'\n\n'"</details>"
      elif [[ "${status}" != removed ]] && ! cmp -s "${old}" "${new}"; then
        what+=" See **Configuration changes** below."
        diff -U3 --label before --label after "${old}" "${new}" | tail -n +3 > "${work}/config.diff" || true
        config_head="### Configuration changes"
        config_body=$(fenced "$(cut_to_size "${work}/config.diff")" diff)
      fi
    fi
    look+=("${name}")
    [[ "${status}" == added ]] || all_new=false
    rows+=("| ${name} | ${what} |")
  done < "${work}/files"

  # --- Missing harness files of enabled agents ---
  missing=()
  if fetch_file "${head_sha}" .fullsend/config.yaml "${work}/config" && as_json "${work}/config" "${work}/config.json"; then
    sources=$(jq -r "${aname_def}"'
      (.agents // [])[] | select(.enabled != false)
      | select((.source // "") != "" and (.source | test("^[a-z]+://") | not)) | "\(aname)\t\(.source)"' "${work}/config.json")
    while IFS=$'\t' read -r agent source; do
      [[ -n "${source}" ]] || continue
      # Relative to .fullsend. fullsend refuses absolute paths and `..` segments.
      [[ "${source}" != /* && "/${source}/" != */../* ]] || continue
      if ! fetch_file "${head_sha}" ".fullsend/${source}" "${work}/harness" \
          && ! fetch_file "${base_now}" ".fullsend/${source}" "${work}/harness"; then
        missing+=("- **Add $(shown ".fullsend/${source}") before you merge.** The $(shown "${agent}") agent of \`.fullsend/config.yaml\` uses it, and neither this pull request nor $(shown "${base_ref}") has it. Without it, that agent fails.")
      fi
    done <<< "${sources}"
  fi

  notes="${server}/fullsend-ai/fullsend/releases"
  if [[ -z "${from}" ]]; then
    headline="**Installs fullsend \`${to}\` on this repository.** [Release notes](${notes}/tag/${to})."
    merge_effect="- fullsend starts to run on this repository: its agents act on the events of the configuration below."
  elif [[ "${from}" != "${to}" ]]; then
    headline="**Updates fullsend from \`${from}\` to \`${to}\`.** [Release notes](${notes}) of every release after \`${from}\`, [code changes](${server}/fullsend-ai/fullsend/compare/${from}...${to})."
    merge_effect="- The fullsend workflows of this repository run \`${to}\` from the next event."
  else
    headline="**Changes the fullsend setup of this repository.** fullsend stays at \`${to}\`."
    merge_effect="- The fullsend workflows of this repository run with the new files from the next event."
  fi

  compose full > "${work}/comment.md"
  if [[ $(wc -m < "${work}/comment.md") -gt ${max_comment} ]]; then
    compose short > "${work}/comment.md"
    if [[ $(wc -m < "${work}/comment.md") -gt ${max_comment} ]]; then
      echo "::error::the review guide of PR #${pr} is too long for a comment, even without the release analysis and the whole configuration file" >&2
      exit 1
    fi
  fi

  if [[ "${DRY_RUN}" == true ]]; then
    cat "${work}/comment.md"
    continue
  fi
  url=$(gh pr comment "${pr}" --repo "${REPO}" --body-file "${work}/comment.md")
  echo "- \`${REPO}\`: review guide on PR #${pr}: ${url}" >> "${summary}"
done
