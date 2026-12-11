#!/usr/bin/env bash
# Pre-script of the hcc-fullsend-updater-guidance agent. Runs on the runner, before the sandbox
# starts. It fills the agent_input folder of the harness, which fullsend copies into the sandbox:
#   repo/     the files of a listed repository, at the head commit of its install pull request
#   context/  facts.json, pr.diff, manifest.yaml, check-evidence.py, and when they exist
#             review-guide.md, release-analysis.md and release-notes.md
#
# The clone uses no token, so it works for public repositories only. Nothing from the clone is
# run: Git reads no configuration of the runner, so no filter runs, and no submodule is fetched.
# Symbolic links are written as plain files, so that none can point at a file of the runner.
#
# Env: GITHUB_WORKSPACE (a checkout of this repository), GITHUB_REPOSITORY, GH_TOKEN (the read
# token that fullsend gives the script: it covers this repository, and reads public data).
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }

payload="${GITHUB_WORKSPACE:?}/.fullsend/dispatch/event-payload.json"
[[ -f "${payload}" ]] || die "no event payload at ${payload}"
field() { jq -r "$1 // \"\"" "${payload}"; }
repo=$(field .target_repo)
sha=$(field .head_sha)
pr=$(field .pull_request.number)
manifest=$(field .manifest)
install_bot=$(field .install_app_bot)
analysis_bot=$(field .analysis_bot)
source_repo="${GITHUB_REPOSITORY:?}"
owner="${source_repo%%/*}"

# Values of the payload: checked before they reach a path or a command.
sha_re='^[0-9a-f]{40}([0-9a-f]{24})?$'
stable_re='^v[0-9]+\.[0-9]+\.[0-9]+$'
bot_re='^[A-Za-z0-9-]+\[bot\]$'
[[ "${repo}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "${repo,,}" == "${owner,,}/"* && "${repo#*/}" != . && "${repo#*/}" != .. ]] \
  || die "not a repository of this organization: ${repo}"
[[ "${sha}" =~ ${sha_re} ]] || die "not a commit: ${sha}"
[[ "${pr}" =~ ^[1-9][0-9]*$ ]] || die "not a pull request number: ${pr}"
[[ "${manifest}" =~ ^manifests/[A-Za-z0-9_.-]+\.ya?ml$ && -f "${GITHUB_WORKSPACE}/${manifest}" ]] || die "not a manifest: ${manifest}"
[[ "${install_bot}" =~ ${bot_re} && "${analysis_bot}" =~ ${bot_re} ]] || die "not the login of an App: ${install_bot}, ${analysis_bot}"

# The agent_input folder of the harness. Paths in the harness start at .fullsend/.
dest="${GITHUB_WORKSPACE}/.fullsend/inputs/hcc-fullsend-updater-guidance"
rm -rf "${dest}/repo" "${dest}/context"
mkdir -p "${dest}/repo" "${dest}/context"
ctx="${dest}/context"
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

# --- The pull request and its merge base ---
pr_json=$(gh api "repos/${repo}/pulls/${pr}")
base_ref=$(jq -r '.base.ref' <<< "${pr_json}")
base_sha=$(jq -r '.base.sha' <<< "${pr_json}")
merge_base=$(gh api "repos/${repo}/compare/${base_sha}...${sha}" --jq '.merge_base_commit.sha')
[[ "${merge_base}" =~ ${sha_re} ]] || die "no merge base for ${repo}#${pr}"

# --- The clone ---
# No user or system git configuration: no credential helper, no filter, no URL rewrite.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
started=${SECONDS}
format=sha1
[[ ${#sha} -eq 40 ]] || format=sha256
git init -q --object-format="${format}" "${dest}/repo"
in_repo() { git -C "${dest}/repo" -c core.symlinks=false "$@"; }
in_repo fetch -q --depth 1 --no-tags "https://github.com/${repo}.git" "${sha}" "${merge_base}"
in_repo checkout -q --detach "${sha}"

# What the pull request changes. A long diff is cut: the agent has the files themselves.
max_diff_bytes="${MAX_DIFF_BYTES:-400000}"
in_repo diff --no-color -M "${merge_base}" "${sha}" > "${work}/pr.diff"
diff_cut=false
if [[ $(wc -c < "${work}/pr.diff") -gt ${max_diff_bytes} ]]; then
  diff_cut=true
  # iconv drops a UTF-8 sequence cut in half, but exits 1 if it ends the input: || true.
  head -c "${max_diff_bytes}" "${work}/pr.diff" | iconv -c -f UTF-8 -t UTF-8 > "${ctx}/pr.diff" || true
  printf '\n(diff cut here)\n' >> "${ctx}/pr.diff"
else
  cp "${work}/pr.diff" "${ctx}/pr.diff"
fi
in_repo diff --name-status --no-renames "${merge_base}" "${sha}" > "${work}/changed"

# The fullsend release before and after: the first `# vX.Y.Z` of the shim workflow, as in
# review-guide.sh. Without a shim at the head, the pin of the manifest.
version_of() { grep -oE '# v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?' | head -n 1 | cut -c3- || true; }
shim=.github/workflows/fullsend.yaml
from=$(in_repo show "${merge_base}:${shim}" 2> /dev/null | version_of) || true
to=$(in_repo show "${sha}:${shim}" 2> /dev/null | version_of) || true
[[ -n "${to}" ]] || to=$(yq '.github.fullsend_ref // ""' "${GITHUB_WORKSPACE}/${manifest}")
if [[ -z "${from}" ]]; then
  kind=first-install
elif [[ "${from}" != "${to}" ]]; then
  kind=update
else
  kind=config-change
fi

# The agent needs the files only.
rm -rf "${dest}/repo/.git"
files=$(find "${dest}/repo" -type f | wc -l | tr -d ' ')
links=$(find "${dest}/repo" -type l | wc -l | tr -d ' ')
[[ "${links}" -eq 0 ]] || die "the clone holds symbolic links"
echo "Cloned ${repo} at ${sha:0:7} in $((SECONDS - started)) s: ${files} files, $(du -sk "${dest}/repo" | cut -f1) KB. ${kind}: ${from:-none} to ${to}."

# --- The manifest, and the check of the cited lines that the agent runs on its result ---
cp "${GITHUB_WORKSPACE}/${manifest}" "${ctx}/manifest.yaml"
cp "${GITHUB_WORKSPACE}/.fullsend/scripts/check-evidence-hcc-fullsend-updater-guidance.py" "${ctx}/check-evidence.py"

# --- The review guide: the last one that the install App posted on the pull request ---
# The marker is the one that review-guide.sh writes: keep equal.
comments=$(gh api --paginate "repos/${repo}/issues/${pr}/comments?per_page=100" | jq -s 'add // []')
guide=$(jq -c --arg bot "${install_bot}" --arg re '<!-- hcc-fullsend-updater:review-guide:head=(?<h>[0-9a-f]+) ' '
  [.[] | select(.user.login == $bot) | . as $c | (.body | capture($re)?) | {head: .h, body: $c.body}]
  | last // empty' <<< "${comments}")
guide_state=none
if [[ -n "${guide}" ]]; then
  jq -r '.body' <<< "${guide}" > "${ctx}/review-guide.md"
  guide_state=other-commit
  [[ "$(jq -r '.head' <<< "${guide}")" != "${sha}" ]] || guide_state=this-commit
fi

# --- The release analysis and the release notes, for an update ---
# The analysis is the comment that post-hcc-fullsend-updater.sh wrote on the last merged bump
# pull request of the manifest, for its merged commit and this release. Only the comments of the
# analysis App are read: anyone can comment on a public pull request.
analysis=false
read_analysis() {
  local name bumps number head found
  name=$(basename "${manifest}")
  bumps=$(gh api "repos/${source_repo}/pulls?state=closed&head=${owner}:fullsend/manifests-bump-${name%.*}&sort=updated&direction=desc&per_page=30" \
    --jq '[.[] | select(.merged_at != null)] | sort_by(.merged_at) | reverse | .[] | "\(.number)\t\(.head.sha)"') || return 1
  while IFS=$'\t' read -r number head; do
    [[ -n "${number}" ]] || continue
    found=$(gh api --paginate "repos/${source_repo}/issues/${number}/comments?per_page=100" \
      | jq -s -c --arg bot "${analysis_bot}" --arg m "${manifest}" --arg tag "${to}" --arg head "${head:0:7}" '
          [.[][] | select(.user.login == $bot)
           | select(.body | split("\n")[0]
               | startswith("### Release analysis: fullsend ")
                 and endswith(" to " + $tag + " for `" + $m + "` (commit " + $head + ")"))]
          | last // empty') || return 1
    [[ -n "${found}" ]] || continue
    jq -r '.body' <<< "${found}" > "${ctx}/release-analysis.md"
    analysis=true
    return 0
  done <<< "${bumps}"
}

# The functions below are those of the prepare job of the Analyze workflow: keep equal. Only the
# size limit differs: these notes go into a file, not into a job output.
MAX_NOTES_BYTES=200000
NOTES_DIR="${work}/notes"

# True when version $1 is newer than $2.
ver_gt() {
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" == "$1" ]]
}

# All stable releases with their notes, fetched once. Captured first: set -e ignores
# a failing process substitution.
fetch_releases() {
  all_releases="$(mktemp)"
  gh api --paginate 'repos/fullsend-ai/fullsend/releases?per_page=100' \
    --jq '[.[] | select(.draft == false and .prerelease == false) | {tag_name, body}]' | jq -s 'add' > "${all_releases}"
  # Only vX.Y.Z tags (see check_stable).
  release_tags=$(jq -r '.[].tag_name | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))' "${all_releases}" | sort -V)
  mkdir -p "${NOTES_DIR}"
}

# Bug fixes, refactoring and "others" rarely need a decision, so those sections are
# dropped, except breaking changes (`!` before the colon, in any type), which are kept
# under their heading.
filter_body() {
  awk '
    /^#+ / {
      drop = ($0 ~ /^#+ (Bug Fixes|Refactoring|Others)[[:space:]]*$/)
      head = $0
      shown = 0
    }
    !drop { print; next }
    /^[*-] .*[)a-z]!: / {
      if (!shown) { print head; shown = 1 }
      print
    }
  '
}

# Agents release notes: one `* type(scope): title by @user in <URL>` per PR. All are
# kept (`!` marks a breaking change), shortened to `(fullsend-ai/agents#N)`; the
# surrounding lines and the `What's Changed` heading are dropped.
filter_agents_body() {
  awk '
    /^#+ / { drop = ($0 ~ /^#+ New Contributors[[:space:]]*$/) }
    /^#+ What.s Changed[[:space:]]*$/ || /^Synced with / || /^\*\*Full Changelog\*\*/ || /^[[:space:]]*$/ { next }
    !drop { print }
  ' | sed -E 's~ by @[^ ]+ in https://github\.com/fullsend-ai/agents/pull/([0-9]+)$~ (fullsend-ai/agents#\1)~'
}

# Writes the notes of the releases after $1 up to $2 to ${NOTES_DIR}/$1_$2.md, from
# ${all_releases} and ${release_tags} (see fetch_releases).
collect_notes() {
  local from="$1" to="$2" tags=() agents_tags=() bodies agents_dir agents_body raw link agents_bytes cap notes_file t a i
  # Stable releases after the pin up to the target, oldest first.
  while read -r t; do
    if [[ -n "${t}" ]] && ver_gt "${t}" "${from}" && ! ver_gt "${t}" "${to}"; then
      tags+=("${t}")
    fi
  done <<< "${release_tags}"
  if [[ ${#tags[@]} -eq 0 ]]; then
    echo "::error::no stable release found after ${from} up to ${to}" >&2
    exit 1
  fi

  # Each release since v0.52.0 links its fullsend-ai/agents release, whose notes are
  # collected too. Only stable tags are followed (the trailing-character guard rejects
  # v1.2.3-rc.1).
  agents_link='https://github\.com/fullsend-ai/agents/releases/tag/v[0-9]+\.[0-9]+\.[0-9]+([^0-9A-Za-z.-]|$)'
  bodies="$(mktemp -d)" agents_dir="$(mktemp -d)"
  for i in "${!tags[@]}"; do
    raw=$(jq -r --arg t "${tags[i]}" '.[] | select(.tag_name == $t) | .body // ""' "${all_releases}")
    filter_body <<< "${raw}" > "${bodies}/${i}"
    agents_tags[i]=""
    link=$(grep -oE "${agents_link}" <<< "${raw}" | head -1 || true)
    [[ "${link}" =~ /(v[0-9]+\.[0-9]+\.[0-9]+) ]] && agents_tags[i]="${BASH_REMATCH[1]}"
    if [[ -n "${agents_tags[i]}" ]]; then
      if ! agents_body=$(gh api "repos/fullsend-ai/agents/releases/tags/${agents_tags[i]}" --jq '.body // ""'); then
        echo "::error::could not read the fullsend-ai/agents ${agents_tags[i]} release that fullsend ${tags[i]} links to" >&2
        exit 1
      fi
      filter_agents_body <<< "${agents_body}" > "${agents_dir}/${i}"
    fi
  done

  # The agents notes are never cut (a cut could drop a breaking change): their bytes come
  # off the budget first. The fullsend notes split the rest evenly, 500 bytes at least
  # each; a longer release is cut.
  agents_bytes=$(find "${agents_dir}" -type f -exec cat {} + | wc -c)
  cap=$(( (MAX_NOTES_BYTES - agents_bytes) / ${#tags[@]} ))
  (( cap >= 500 )) || cap=500

  notes_file="${NOTES_DIR}/${from}_${to}.md"
  : > "${notes_file}"
  for i in "${!tags[@]}"; do
    t="${tags[i]}" a="${agents_tags[i]}"
    {
      printf '## %s (https://github.com/fullsend-ai/fullsend/releases/tag/%s)\n\n' "${t}" "${t}"
      if [[ $(wc -c < "${bodies}/${i}") -gt ${cap} ]]; then
        # iconv drops a UTF-8 sequence cut in half, but exits 1 if it ends the input: || true.
        head -c "${cap}" "${bodies}/${i}" | iconv -c -f UTF-8 -t UTF-8 || true
        printf '\n\n_(release notes truncated)_'
      else
        cat "${bodies}/${i}"
      fi
      printf '\n\n'
      if [[ -n "${a}" ]]; then
        printf '### fullsend-ai/agents %s (https://github.com/fullsend-ai/agents/releases/tag/%s)\n\n' "${a}" "${a}"
        cat "${agents_dir}/${i}"
        printf '\n'
      fi
    } >> "${notes_file}"
  done
}

# Both are context: the agent still reads the repository without them, and is told what is missing.
notes=false
if [[ "${kind}" == update ]]; then
  read_analysis || echo "::warning::cannot read the bump pull requests of ${manifest}: the agent gets no release analysis"
  if [[ "${from}" =~ ${stable_re} && "${to}" =~ ${stable_re} ]]; then
    # In the background, then `wait`: the functions stop at a command that fails only where
    # `set -e` works, as in the Analyze workflow, and bash ignores it in the condition of an `if`.
    (fetch_releases; collect_notes "${from}" "${to}") &
    if wait $!; then
      cp "${NOTES_DIR}/${from}_${to}.md" "${ctx}/release-notes.md"
      notes=true
    fi
  fi
  [[ "${notes}" == true ]] || echo "::warning::cannot read the release notes after ${from} up to ${to}: the agent gets none"
fi

jq -n --arg repo "${repo}" --argjson pr "${pr}" --arg sha "${sha}" --arg base_ref "${base_ref}" \
  --arg kind "${kind}" --arg from "${from}" --arg to "${to}" --arg manifest "${manifest}" \
  --arg source_repo "${source_repo}" --argjson diff_cut "${diff_cut}" --arg guide "${guide_state}" \
  --argjson analysis "${analysis}" --argjson notes "${notes}" --rawfile changed "${work}/changed" \
  '{repo: $repo, pull_request: $pr, head_sha: $sha, base_ref: $base_ref, kind: $kind, from: $from,
    to: $to, manifest: $manifest, manifest_repo: $source_repo, diff_cut: $diff_cut,
    review_guide: $guide, release_analysis: $analysis, release_notes: $notes,
    changed_files: [$changed | split("\n")[] | select(. != "") | split("\t") | {status: .[0], path: .[1]}]}' \
  > "${ctx}/facts.json"
jq -c 'del(.changed_files) + {changed_files: (.changed_files | length)}' "${ctx}/facts.json"
