#!/usr/bin/env bash
# Builds the matrix of the install workflow: one entry per repository to install.
#
# On a push, the manifests changed by the push, and in each only the repositories whose
# effective inputs changed: their own entry, or anything outside the `repos` list (the
# defaults and the fullsend_ref pin) changed. On a manual run, every repository of the
# manifest input (all manifests when it is empty), or those of the repos input.
#
# A repository is installed from one manifest only, and only when it belongs to this
# organization: the plan fails when it would install another one, or when it cannot read a
# manifest.
#
# Env: EVENT_NAME, GITHUB_OUTPUT, GITHUB_REPOSITORY_OWNER; BEFORE and AFTER (push);
# INPUT_MANIFEST, INPUT_REPOS (manual).
# Output: matrix, a JSON list of {manifest, repo, name, tag}.
# Run from the root of a checkout with the history of the push.
set -euo pipefail

: "${EVENT_NAME:?}" "${GITHUB_OUTPUT:?}" "${GITHUB_REPOSITORY_OWNER:?}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"

# Values from the manifests reach shell commands and `gh` arguments in later jobs.
manifest_re='^manifests/[A-Za-z0-9_.-]+\.ya?ml$'
repo_re='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
tag_re='^v[0-9]+\.[0-9]+\.[0-9]+$'

all_manifests() { git ls-files 'manifests/*.yaml' 'manifests/*.yml'; }

before=''
manifests=()
if [[ "${EVENT_NAME}" == push ]]; then
  if [[ "${BEFORE:?}" =~ ^0+$ ]] || ! git cat-file -e "${BEFORE}^{commit}" 2> /dev/null; then
    echo "No usable previous commit: every manifest is a candidate."
    mapfile -t manifests < <(all_manifests)
  else
    before="${BEFORE}"
    # --no-renames: a manifest renamed and edited in one push is listed as an added file.
    # Git would call it a rename, which the filter drops, and none of its repositories would
    # be installed.
    mapfile -t manifests < <(git diff --name-only --no-renames --diff-filter=AM "${before}" "${AFTER:?}" -- 'manifests/*.yaml' 'manifests/*.yml')
  fi
elif [[ -n "${INPUT_MANIFEST:-}" ]]; then
  manifests=("${INPUT_MANIFEST}")
else
  mapfile -t manifests < <(all_manifests)
fi
# The repos input, one per line.
wanted=$(tr ', ' '\n\n' <<< "${INPUT_REPOS:-}")

# What decides the install of repository $2 of manifest $1 (a file), as JSON.
fingerprint() {
  local file="$1" repo="$2"
  [[ -s "${file}" ]] || { echo null; return; }
  # Two calls: `del` edits the document it runs on, which would empty the entry.
  # The defaults and the pin, not the GitLab section: it does not decide a GitHub install.
  yq -o=json -I0 'del(.github.repos) | del(.gitlab)' "${file}"
  # Every entry with this name, not the first one: a second entry for a repository is a
  # change, so the push that adds it reaches the check below and is refused.
  R="${repo}" yq -o=json -I0 '[.github.repos[] | select(.name == strenv(R))]' "${file}"
}

# Every repository of every manifest, with the manifest that lists it. In lower case: GitHub
# ignores the case of a name, so two spellings are one repository.
# The names of the files go through a file, with NUL between them, and the output of yq
# through a variable: `set -e` does not see a command that fails in `< <(...)`, and a manifest
# that cannot be read would then seem to list nothing.
listed="$(mktemp)"
git ls-files -z 'manifests/*.yaml' 'manifests/*.yml' > "${listed}.files"
while IFS= read -r -d '' m; do
  if ! names=$(yq '(.github.repos // [])[].name' "${m}"); then
    echo "::error::cannot read ${m}: the plan cannot tell which repositories it lists"
    exit 1
  fi
  while read -r name; do
    [[ -n "${name}" ]] || continue
    printf '%s\t%s\n' "${name,,}" "${m}" >> "${listed}"
  done <<< "${names}"
done < "${listed}.files"

matrix='[]'
for f in "${manifests[@]}"; do
  [[ -n "${f}" ]] || continue
  [[ "${f}" =~ ${manifest_re} && -f "${f}" ]] || { echo "::error::not a manifest: ${f}"; exit 1; }
  tag=$(yq '.github.fullsend_ref // ""' "${f}")
  if [[ "$(yq '(.gitlab.repos // []) | length' "${f}")" -gt 0 ]]; then
    echo "::warning::${f}: GitLab repositories are not installed by this workflow"
  fi
  mapfile -t repos < <(yq '(.github.repos // [])[].name' "${f}")
  [[ ${#repos[@]} -gt 0 ]] || { echo "${f}: no GitHub repository"; continue; }
  [[ "${tag}" =~ ${tag_re} ]] || { echo "::error::${f}: github.fullsend_ref is not a release tag: '${tag}'"; exit 1; }

  old="$(mktemp)"
  : > "${old}"
  if [[ -n "${before}" ]]; then git show "${before}:${f}" > "${old}" 2> /dev/null || :; fi
  for repo in "${repos[@]}"; do
    [[ "${repo}" =~ ${repo_re} ]] || { echo "::error::${f}: '${repo}' is not an owner/name repository (globs are not supported)"; exit 1; }
    if [[ "${EVENT_NAME}" == push ]]; then
      if [[ -n "${before}" && "$(fingerprint "${f}" "${repo}")" == "$(fingerprint "${old}" "${repo}")" ]]; then
        echo "${f}: ${repo} unchanged"
        continue
      fi
    elif [[ -n "${INPUT_REPOS:-}" ]] && ! grep -qxF "${repo}" <<< "${wanted}"; then
      continue
    fi
    # The owners of a manifest decide for the repositories it lists, and for no other one.
    owner="${repo%%/*}"
    if [[ "${owner,,}" != "${GITHUB_REPOSITORY_OWNER,,}" ]]; then
      echo "::error::${f}: ${repo} is not a repository of ${GITHUB_REPOSITORY_OWNER}"
      exit 1
    fi
    mapfile -t listers < <(awk -F'\t' -v r="${repo,,}" '$1 == r {print $2}' "${listed}")
    if [[ ${#listers[@]} -ne 1 ]]; then
      echo "::error::${repo} is listed ${#listers[@]} times (${listers[*]}): a repository belongs to one manifest"
      exit 1
    fi
    matrix=$(jq -c --arg m "${f}" --arg r "${repo}" --arg t "${tag}" '. + [{manifest: $m, repo: $r, name: ($r | split("/")[1]), tag: $t}]' <<< "${matrix}")
  done
done

# A requested repository that no selected manifest lists is a typo, not something to skip.
if [[ "${EVENT_NAME}" != push ]]; then
  missing=0
  while read -r want; do
    [[ -n "${want}" ]] || continue
    if ! jq -e --arg w "${want}" 'any(.[]; .repo == $w)' <<< "${matrix}" > /dev/null; then
      echo "::error::${want} is not listed in the selected manifests"
      missing=1
    fi
  done <<< "${wanted}"
  [[ "${missing}" -eq 0 ]] || exit 1
fi

echo "matrix=${matrix}" >> "${GITHUB_OUTPUT}"
{
  echo "### Repositories to install"
  echo
  if [[ "${matrix}" == '[]' ]]; then echo "None."; else jq -r '.[] | "- `\(.repo)` from `\(.manifest)` at \(.tag)"' <<< "${matrix}"; fi
} >> "${summary}"
