#!/usr/bin/env bash
# Lists the install pull requests that need AI guidance, and builds the matrix of the dispatch.
#
# It reads the open pull requests of the repositories that this Install run took. An install pull
# request is one that the install App opened from the branch fullsend/bump-<tag> or
# fullsend/scaffold-install of the repository itself. It needs guidance when no comment of the
# App ends with the guidance marker of its head commit. The repositories that are archived are
# skipped: the install App cannot comment there.
#
# Env: GH_TOKEN (read token), REPO (this repository), GITHUB_OUTPUT, REPOS (the matrix of the plan
# job of the workflow: a JSON list of {manifest, repo}), INSTALL_APP_BOT and ANALYSIS_BOT
# (logins), GUIDANCE_MARKER (from the workflow: post.sh writes it), WORKFLOW_FILE (the file of
# this workflow); optional MAX_ROWS (20).
# Outputs: count; matrix, for reusable-dispatch.yml; rows, a JSON list of {artifact, repo, name,
# pr, head_sha, manifest} for the jobs that publish; fullsend_version.
# Run from the root of a checkout of this repository.
set -euo pipefail

: "${GH_TOKEN:?}" "${REPO:?}" "${GITHUB_OUTPUT:?}" "${REPOS:?}" "${INSTALL_APP_BOT:?}" "${ANALYSIS_BOT:?}"
: "${GUIDANCE_MARKER:?}" "${WORKFLOW_FILE:?}"
MAX_ROWS="${MAX_ROWS:-20}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
agent="hcc-fullsend-updater-guidance"

# Values from the manifests and from pull requests reach commands in later jobs.
manifest_re='^manifests/[A-Za-z0-9_.-]+\.ya?ml$'
repo_re='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
branch_re='^fullsend/(bump-v[0-9]+\.[0-9]+\.[0-9]+|scaffold-install)$'
sha_re='^[0-9a-f]{40}([0-9a-f]{24})?$'

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

nothing_to_do() {
  echo "$1"
  echo "$1" >> "${summary}"
  {
    echo "count=0"
    echo 'matrix={"include":[]}'
    echo "rows=[]"
  } >> "${GITHUB_OUTPUT}"
  exit 0
}

# The version of the dispatch pin: the `# vX.Y.Z` comment on the reusable-dispatch.yml@ line of
# this workflow, checked against the SHA on that line. The same check as in the Analyze workflow.
line=$(grep -E '^\s*uses: fullsend-ai/fullsend/.github/workflows/reusable-dispatch.yml@' ".github/workflows/${WORKFLOW_FILE}" || true)
version=$(sed -E 's/.*#\s*(\S+)\s*$/\1/' <<< "${line}")
if [[ -z "${version}" || "${version}" == "${line}" ]]; then
  echo "::error::could not resolve fullsend version from the reusable-dispatch.yml@ line" >&2
  exit 1
fi
pin_sha=$(sed -E 's/.*reusable-dispatch\.yml@([0-9a-f]{40}).*/\1/' <<< "${line}")
release_sha=$(gh api "repos/fullsend-ai/fullsend/commits/${version}" --jq .sha)
if [[ "${pin_sha}" != "${release_sha}" ]]; then
  echo "::error::the reusable-dispatch.yml@ line pins ${pin_sha}, which is not ${version} (${release_sha})" >&2
  exit 1
fi
echo "fullsend_version=${version}" >> "${GITHUB_OUTPUT}"

# Prints "number id head_sha" for each install pull request in the JSON list on stdin: opened by
# the install App, from an install branch of the repository itself.
install_prs() {
  jq -r --arg bot "${INSTALL_APP_BOT}" --arg re "${branch_re}" '
    .[] | select(.user.login == $bot and (.head.ref | test($re)) and .head.repo.id == .base.repo.id)
    | [.number, .id, .head.sha] | @tsv'
}

# Succeeds when a comment of the install App on pull request $2 of $1 ends with the guidance
# marker of commit $3. Returns 2 when the comments cannot be read.
has_guidance() {
  local comments
  comments=$(gh api --paginate "repos/$1/issues/$2/comments?per_page=100") || return 2
  jq -s -e --arg bot "${INSTALL_APP_BOT}" --arg re "(^|\n)<!-- ${GUIDANCE_MARKER}$3 [a-z]+ -->\\s*\$" \
    '[.[][] | select(.user.login == $bot) | select(.body | test($re))] | length > 0' <<< "${comments}" > /dev/null
}

# Candidates, one per line: repository, manifest, then the fields of install_prs.
candidates="${work}/candidates"
: > "${candidates}"
# Through a variable: `set -e` does not see a command that fails in `<<< "$(...)"`.
repos=$(jq -r '.[] | [.manifest, .repo] | @tsv' <<< "${REPOS}")
while IFS=$'\t' read -r manifest repo; do
  [[ -n "${manifest}${repo}" ]] || continue
  [[ "${manifest}" =~ ${manifest_re} && "${repo}" =~ ${repo_re} ]] \
    || { echo "::error::unexpected values in the matrix of the plan job" >&2; exit 1; }
  if ! open=$(gh api --paginate "repos/${repo}/pulls?state=open&per_page=100" \
    | jq -s -c 'add // [] | map(select(.base.repo.archived != true))'); then
    echo "::warning::cannot list the pull requests of ${repo}: skipped"
    continue
  fi
  while IFS= read -r found; do
    [[ -n "${found}" ]] || continue
    IFS=$'\t' read -r number _ sha <<< "${found}"
    rc=0
    has_guidance "${repo}" "${number}" "${sha}" || rc=$?
    case "${rc}" in
      0) echo "${repo}#${number} has guidance for ${sha:0:7}" ;;
      1) printf '%s\t%s\t%s\n' "${repo}" "${manifest}" "${found}" >> "${candidates}" ;;
      *) echo "::warning::cannot read the comments of ${repo}#${number}: skipped" ;;
    esac
  done <<< "$(install_prs <<< "${open}")"
done <<< "${repos}"

total=$(wc -l < "${candidates}" | tr -d ' ')
[[ "${total}" -gt 0 ]] || nothing_to_do "No install pull request needs guidance."
if [[ "${total}" -gt "${MAX_ROWS}" ]]; then
  echo "::notice::${total} pull requests need guidance: this run takes ${MAX_ROWS}. The others get it from a later run that takes their repository."
fi

# status_repo and status_number give each pull request its own concurrency group in the dispatch.
# They cannot name the other repository: fullsend asks the mint for a token of status_repo, and
# the mint gives this repository a token for itself only. So they name this repository and the ID
# of the pull request, which is no issue number here: each job then warns that it could not
# reconcile a status comment.
entries="${work}/entries"
rows="${work}/rows"
: > "${entries}"
: > "${rows}"
index=0
while IFS=$'\t' read -r repo manifest number id sha; do
  [[ "${index}" -lt "${MAX_ROWS}" ]] || break
  [[ "${sha}" =~ ${sha_re} && "${number}" =~ ^[1-9][0-9]*$ && "${id}" =~ ^[1-9][0-9]*$ ]] \
    || { echo "::error::unexpected values for a pull request of ${repo}" >&2; exit 1; }
  url="https://github.com/${repo}/pull/${number}"
  artifact="fullsend-${agent}"
  [[ "${index}" -eq 0 ]] || artifact+=".matrix-${index}"
  jq -c -n --arg agent "${agent}" --arg source "${REPO}" --arg id "${id}" --arg repo "${repo}" \
    --arg manifest "${manifest}" --arg sha "${sha}" --argjson number "${number}" --arg url "${url}" \
    --arg install_bot "${INSTALL_APP_BOT}" --arg analysis_bot "${ANALYSIS_BOT}" \
    '{agent: $agent, source_repo: $source, role: "review", status_repo: $source, status_number: $id,
      event_payload: {target_repo: $repo, manifest: $manifest, head_sha: $sha,
        install_app_bot: $install_bot, analysis_bot: $analysis_bot,
        pull_request: {number: $number, html_url: $url}}}' >> "${entries}"
  jq -c -n --arg artifact "${artifact}" --arg repo "${repo}" --argjson number "${number}" \
    --arg sha "${sha}" --arg manifest "${manifest}" \
    '{artifact: $artifact, repo: $repo, name: ($repo | split("/")[1]), pr: $number, head_sha: $sha,
      manifest: $manifest}' >> "${rows}"
  echo "- \`${repo}\`: PR #${number} at ${sha:0:7}" >> "${summary}"
  index=$((index + 1))
done < "${candidates}"

{
  echo "count=${index}"
  echo "matrix=$(jq -c -s '{include: .}' "${entries}")"
  echo "rows=$(jq -c -s '.' "${rows}")"
} >> "${GITHUB_OUTPUT}"
echo "Guidance for ${index} pull request(s)"
