#!/usr/bin/env bash
# Updates the fullsend files that `fullsend repos install` does not manage in a target
# repository, and adds them to the branch of the pull request that install opened (or opens
# a pull request of their own when install had nothing to deliver).
#
# What it finds, with no list of files to maintain:
#   - the pins of fullsend in any workflow of .github/workflows: a
#     `uses: fullsend-ai/fullsend[/path]@<sha> # <tag>` line, and the `version:` of the step
#     that uses the `fullsend-ai/fullsend@<sha>` action;
#   - the base pin of each local agent harness (`fullsend agent update`);
#   - the sandbox image of a harness that has no base, which is re-pinned to the image of the
#     fleet triage harness of the same agents release.
# A file the install pull request changes is left to install.
#
# Env: REPO, TAG (the release the manifest pins), GH_TOKEN (token of the target repo), RUN_URL.
# DRY_RUN=true writes nothing to GitHub: it prints the edits.
# Run from the root of a checkout of the default branch of REPO, with the fullsend CLI of TAG.
# In the Install workflow, `fullsend` runs the CLI in a container that sees FULLSEND_WRITABLE
# and nothing else of the checkout. The plain CLI ignores that variable.
set -euo pipefail

: "${REPO:?}" "${TAG:?}"
DRY_RUN="${DRY_RUN:-false}"
RUN_URL="${RUN_URL:-the workflow runs}"
WORK="${RUNNER_TEMP:-/tmp}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
shopt -s nullglob

[[ "${TAG}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "::error::not a release tag: ${TAG}" >&2; exit 1; }

DEFAULT_BRANCH=$(gh api "repos/${REPO}" --jq '.default_branch')
title="chore: update the non-managed fullsend files for ${TAG}"
# One line on the log and in the step summary.
say() {
  echo "$*"
  echo "- \`${REPO}\`: $*" >> "${summary}"
}
# The text of the pull request or its comment: the files given as arguments.
body() {
  printf 'Updated the fullsend files that `fullsend repos install` does not manage, for %s:\n\n' "${TAG}"
  printf -- '- `%s`\n' "$@"
}

target_sha=$(gh api "repos/fullsend-ai/fullsend/commits/${TAG}" --jq '.sha')
[[ "${target_sha}" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::no commit SHA for ${TAG}" >&2; exit 1; }

# --- 0. Find the install pull request ------------------------------------
# The branch install uses for this release, matched exactly: another fullsend/ branch of this
# repository is not install's (this repository holds the hcc-fullsend-updater bump PRs itself,
# and an older release's branch may still be open).
BRANCH="fullsend/bump-${TAG}"
pr=''
if [[ "${DRY_RUN}" != "true" ]]; then
  # `--head` also matches fork PRs with the same branch name: never edit one of those.
  pr=$(gh pr list --repo "${REPO}" --head "${BRANCH}" --state open --json number,isCrossRepository \
    --jq '[.[] | select(.isCrossRepository | not)][0].number // empty')
fi

# Set before the edits, so that a failure anywhere after the install PR exists is said on it.
on_exit() {
  local rc=$?
  if [[ ${rc} -ne 0 && -n "${pr}" ]]; then
    gh pr comment "${pr}" --repo "${REPO}" --body "**This install PR may be incomplete.** The install run failed while it updated the non-managed fullsend files (${RUN_URL}). Check the run before merging, then re-run the workflow." || true
  fi
  exit "${rc}"
}
trap on_exit EXIT

# --- 1. Edit the files locally ------------------------------------------
pin_re='uses: fullsend-ai/fullsend(/[^@ ]+)?@'
for f in .github/workflows/*.yml .github/workflows/*.yaml; do
  grep -qE "${pin_re}" "${f}" || continue
  sed -E -i "s|(${pin_re})[0-9a-f]{40}( +# *)[^ ]+|\1${target_sha}\3${TAG}|" "${f}"
  # The version of the fullsend action is in the `with:` of its step, which ends at the next
  # list item.
  awk -v tag="${TAG}" '
    /uses: fullsend-ai\/fullsend@/ { inact = 1; print; next }
    inact && /^[[:space:]]*-[[:space:]]/ { inact = 0 }
    inact && /^[[:space:]]+version:[[:space:]]+v[0-9][^ ]*[[:space:]]*$/ { sub(/v[0-9][^ ]*[[:space:]]*$/, tag); inact = 0 }
    { print }' "${f}" > "${WORK}/workflow.tmp"
  cat "${WORK}/workflow.tmp" > "${f}"
done

if [[ -f .fullsend/config.yaml ]]; then
  # fullsend-ai/agents is tagged with every fullsend release. Without a SHA, `agent update`
  # would pin a harness base to agents main instead.
  agents_sha=$(gh api "repos/fullsend-ai/agents/commits/${TAG}" --jq '.sha')
  [[ "${agents_sha}" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::no fullsend-ai/agents commit for ${TAG}" >&2; exit 1; }

  # Captured first, not read through `< <(...)`: set -e ignores a failing process
  # substitution, which would skip every re-pin without an error.
  export FULLSEND_WRITABLE=.fullsend
  list=$(fullsend agent list --fullsend-dir .fullsend)
  # The names are read from the first column of a table. Its first line must be the header
  # known here, or the message for a configuration with no agent: with another format, an
  # agent would be skipped without an error.
  first=$(head -n 1 <<< "${list}")
  if [[ "${first}" =~ ^NAME[[:space:]]+SOURCE ]]; then
    agents=$(awk 'NR > 1 {print $1}' <<< "${list}")
  elif [[ "${first}" == *'No agents registered'* ]]; then
    agents=''
  else
    echo "::error::unexpected output of fullsend agent list: ${first}" >&2
    exit 1
  fi
  while read -r agent; do
    [[ -n "${agent}" ]] || continue
    if out=$(fullsend agent update "${agent}" "${agents_sha}" --fullsend-dir .fullsend 2>&1); then
      echo "re-pinned agent ${agent}"
    elif grep -q 'nothing to update' <<< "${out}"; then
      echo "agent ${agent}: no upstream base to re-pin"
    else
      echo "::error::agent update ${agent} failed: ${out}" >&2
      exit 1
    fi
  done <<< "${agents}"

  # The CLI wrote in .fullsend, and what it wrote is read and committed below. A symbolic
  # link would bring in another file of the runner instead. The list goes through a file,
  # with NUL between the names: a failing git stops the script, and no name is quoted.
  git ls-files -z --modified --others -- .fullsend > "${WORK}/written-by-the-cli"
  while IFS= read -r -d '' path; do
    if [[ -L "${path}" ]]; then
      echo "::error::${path} is a symbolic link" >&2
      exit 1
    fi
  done < "${WORK}/written-by-the-cli"

  image=''
  for h in .fullsend/harness/*.yaml .fullsend/harness/*.yml; do
    [[ -z "$(yq '.base // ""' "${h}")" ]] || continue
    [[ "$(yq '.image // ""' "${h}")" == ghcr.io/fullsend-ai/fullsend-sandbox@sha256:* ]] || continue
    if [[ -z "${image}" ]]; then
      image=$(gh api -H 'Accept: application/vnd.github.raw' \
        "repos/fullsend-ai/agents/contents/harness/triage.yaml?ref=${agents_sha}" | sed -n 's/^image: *//p')
      if ! [[ "${image}" =~ ^ghcr\.io/fullsend-ai/fullsend-sandbox@sha256:[0-9a-f]{64}$ ]]; then
        echo "::error::no fullsend-sandbox image pin in fullsend-ai/agents harness/triage.yaml at ${agents_sha}" >&2
        exit 1
      fi
    fi
    sed -E -i "s|^image: .*\$|image: ${image}|" "${h}"
  done
fi

# What changed. With -z the names come as they are, with NUL between them: without it git
# quotes a name that has a space or a non-ASCII character. Through a file: a failing git
# stops the script.
git status --porcelain -z --untracked-files=all > "${WORK}/status"
changed=()
while IFS= read -r -d '' entry; do
  changed+=("${entry:3}")
done < "${WORK}/status"

if [[ ${#changed[@]} -eq 0 ]]; then
  say "no non-managed fullsend file needs an update"
  exit 0
fi

if [[ "${DRY_RUN}" == "true" ]]; then
  echo "Dry run: nothing is written to GitHub. The edits:"
  git --no-pager diff -U0 --no-color
  say "dry run, would update ${changed[*]}"
  exit 0
fi

# --- 2. Leave to install the files it changes ---------------------------
# With an install PR the edits go to its branch, and a file it changes is install's. Without
# one they go to a branch of their own: it never shares a name with install's, which install
# may create or move later for the same release.
if [[ -n "${pr}" ]]; then
  target="${BRANCH}"
else
  target="fullsend/unmanaged-${TAG}"
fi
# `owned` must not be guessed: a failed call stops the script, or a file of install would be
# overwritten.
owned=''
if [[ -n "${pr}" ]]; then
  owned=$(gh api --paginate "repos/${REPO}/compare/${DEFAULT_BRANCH}...${target}" --jq '.files[].filename')
fi
# Empty when the branch does not exist. Only a 404 says so: any other error stops the script.
if ref=$(gh api "repos/${REPO}/git/ref/heads/${target}" --jq '.object.sha' 2>&1); then
  head_sha="${ref}"
elif grep -q 'HTTP 404' <<< "${ref}"; then
  head_sha=''
else
  echo "::error::could not read the branch ${target}: ${ref}" >&2
  exit 1
fi
handled=()
to_commit=()
for path in "${changed[@]}"; do
  if grep -qxF -- "${path}" <<< "${owned}"; then
    echo "${path}: changed by install, left to it"
    continue
  fi
  handled+=("${path}")
  remote="$(mktemp)"
  # Each part of the path is encoded for the URL.
  url_path=$(jq -rn --arg p "${path}" '$p | split("/") | map(@uri) | join("/")')
  if [[ -n "${head_sha}" ]] \
    && gh api -H 'Accept: application/vnd.github.raw' "repos/${REPO}/contents/${url_path}?ref=${target}" > "${remote}" 2> /dev/null \
    && cmp -s "${remote}" "${path}"; then
    echo "${path}: already up to date on ${target}"
    continue
  fi
  to_commit+=("${path}")
done

# --- 3. Add the edits to the branch as one signed commit ----------------
if [[ ${#to_commit[@]} -gt 0 ]]; then
  if [[ -z "${head_sha}" ]]; then
    # The edits still need a branch.
    head_sha=$(gh api "repos/${REPO}/git/ref/heads/${DEFAULT_BRANCH}" --jq '.object.sha')
    gh api -X POST "repos/${REPO}/git/refs" -f "ref=refs/heads/${target}" -f "sha=${head_sha}" > /dev/null
    echo "created ${target} from ${DEFAULT_BRANCH}"
  fi
  # The contents go through files: a failing base64 stops the script, and a large file does
  # not hit the size limit of an argument.
  : > "${WORK}/additions"
  for p in "${to_commit[@]}"; do
    base64 -w0 "${p}" > "${WORK}/contents.b64"
    jq -n --arg path "${p}" --rawfile contents "${WORK}/contents.b64" '{path: $path, contents: $contents}' >> "${WORK}/additions"
  done
  jq -n \
    --arg repo "${REPO}" --arg branch "${target}" --arg oid "${head_sha}" \
    --arg headline "${title}" \
    --slurpfile additions "${WORK}/additions" \
    '{
      query: "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid url } } }",
      variables: { input: {
        branch: { repositoryNameWithOwner: $repo, branchName: $branch },
        message: { headline: $headline },
        expectedHeadOid: $oid,
        fileChanges: { additions: $additions }
      } }
    }' | gh api graphql --input - --jq '.data.createCommitOnBranch.commit.url'
  echo "committed: ${to_commit[*]}"
fi

# --- 4. Say what was added ----------------------------------------------
# No pull request means install opened none, or an earlier run created the branch and failed
# before the pull request: open it whenever the branch has something the default branch lacks.
if [[ -z "${pr}" ]]; then
  ahead=$(gh api "repos/${REPO}/compare/${DEFAULT_BRANCH}...${target}" --jq '.ahead_by')
  if [[ "${ahead}" -eq 0 ]]; then
    say "non-managed files already up to date"
    exit 0
  fi
  pr_url=$(gh pr create --repo "${REPO}" --head "${target}" --base "${DEFAULT_BRANCH}" \
    --title "${title}" --body "$(body "${handled[@]}")")
  pr="${pr_url##*/}"
  say "updated ${handled[*]} (new PR #${pr})"
elif [[ ${#to_commit[@]} -gt 0 ]]; then
  gh pr comment "${pr}" --repo "${REPO}" --body "$(body "${to_commit[@]}")"
  say "updated ${to_commit[*]} (PR #${pr})"
else
  say "non-managed files already up to date on PR #${pr}"
fi
