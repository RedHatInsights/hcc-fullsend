#!/usr/bin/env bash
# Checks what `fullsend repos install` wrote into the manifests in the install job, and builds
# the manifest of one pull request per manifest that records it.
#
# A first install writes a trace_context block into the entry of the repository, and refuses the
# repository on its next run while the manifest does not have it. The install job cannot commit
# to the default branch, so it keeps the manifest that install wrote, one per repository, and the
# key ID that the repository holds.
#
# Install writes the whole file again: it drops the comments, orders the keys its own way and
# adds an empty `allowed_targets` to each tracker. So the change is read as data, not as a diff.
# A manifest is taken only when, apart from those empty `allowed_targets`, it is the manifest of
# this checkout plus a trace_context for the repository it was written for, in an entry that had
# none. Only that block goes into the pull request, written into the manifest of this checkout,
# which keeps its comments and layout. A block whose key the repository does not hold is skipped
# with a warning: install failed. Any other change is refused: the step summary shows it, for a
# person to commit, and the script fails after writing its outputs.
#
# Env: MATRIX (the matrix of the plan job), CHANGES (repo-<name>.yaml and repo-<name>.key-id per
# repository, no key-id when the install job could not read it), RESULT (an empty directory),
# GITHUB_OUTPUT.
# Output: matrix, a JSON list of {id, manifest, names}, one entry per manifest that gets a pull
# request, with RESULT/<id>/manifest.yaml and RESULT/<id>/body.md.
# Run from the root of a checkout of the commit that the install job installed.
set -euo pipefail

: "${MATRIX:?}" "${CHANGES:?}" "${RESULT:?}" "${GITHUB_OUTPUT:?}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
run_url="${RUN_URL:-the Install run}"

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

# Whether the entry of a repository has a trace_context.
has_trace() {
  R="$1" yq -e '.github.repos[] | select(.name == strenv(R)) | .config.trace_context != null' "$2" > /dev/null 2>&1
}
# The trace_context of a repository, as YAML.
trace_of() {
  R="$1" yq '.github.repos[] | select(.name == strenv(R)) | .config.trace_context' "$2" 2>&1 | head -c 30000
}
# The key ID of the active key, as fullsend computes it: SHA-256 of the public key, first 8 bytes.
key_id_of() {
  R="$1" yq -e '.github.repos[] | select(.name == strenv(R)) | .config.trace_context.verification_keys.active' "$2" \
    | base64 -d | sha256sum | cut -c1-16
}
# The manifest as data, keys sorted, without the repository's trace_context, and without the
# empty allowed_targets and config that install adds.
data_of() {
  R="$2" yq -o=json 'del(.github.repos[] | select(.name == strenv(R)) | .config.trace_context)
    | del(.github.repos[] | select(.name == strenv(R) and (.config | length) == 0) | .config)' "$1" \
    | jq -S 'del(.. | objects | select(.allowed_targets == {}) | .allowed_targets)'
}

refused=false
# Prints what install wrote, for a person to commit. Args: repository, manifest, written, reason.
refuse() {
  echo "::error::${2}: what install wrote for ${1} is not in a pull request: ${4}. Commit the change of the run summary."
  {
    echo "### Commit this change to \`${2}\`"
    echo
    echo "Install wrote it while installing \`${1}\`. No pull request was opened with it: ${4}."
    echo
    if has_trace "${1}" "${work}/base"; then
      echo "The \`trace_context\` of \`${1}\` in the manifest now:"
      echo
      printf '````yaml\n%s\n````\n\n' "$(trace_of "${1}" "${work}/base")"
    fi
    echo "The \`trace_context\` of \`${1}\` that install wrote, if any:"
    echo
    printf '````yaml\n%s\n````\n' "$(trace_of "${1}" "${3}")"
    echo
    echo "The other changes, as data (keys sorted, comments left out):"
    echo
    printf '````diff\n%s\n````\n' "$(diff -u <(data_of "${work}/base" "${1}" | yq -P) <(data_of "${3}" "${1}" | yq -P) 2>&1 | head -c 30000)"
  } >> "${summary}"
  refused=true
}

# The files the script reads. Any other file fails the run, so none is skipped silently.
used=()

out='[]'
id=0
mapfile -t manifests < <(jq -r '[.[].manifest] | unique | .[]' <<< "${MATRIX}")
for m in "${manifests[@]}"; do
  cp -- "${m}" "${work}/base"
  taken=()
  mapfile -t entries < <(jq -r --arg m "${m}" '.[] | select(.manifest == $m) | "\(.repo)\t\(.name)"' <<< "${MATRIX}")
  for entry in "${entries[@]}"; do
    repo="${entry%%$'\t'*}"
    name="${entry#*$'\t'}"
    # A prefix: a name that starts with a dot would make a hidden file, which the upload drops.
    written="${CHANGES}/repo-${name}.yaml"
    key_id="${CHANGES}/repo-${name}.key-id"
    used+=("${written}" "${key_id}")
    [[ -e "${written}" || -L "${written}" ]] || continue
    for f in "${written}" "${key_id}"; do
      if [[ -L "${f}" || ( -e "${f}" && ! -f "${f}" ) ]]; then
        echo "::error::${f} is not a regular file"
        refused=true
        continue 2
      fi
    done

    if ! has_trace "${repo}" "${written}"; then
      refuse "${repo}" "${m}" "${written}" "install wrote no trace_context for this repository"
      continue
    fi
    # Same data without the repository's block. Also refuses a second entry of the repository,
    # and a file yq cannot read.
    if [[ "$(data_of "${work}/base" "${repo}")" != "$(data_of "${written}" "${repo}" 2> /dev/null)" ]]; then
      refuse "${repo}" "${m}" "${written}" "it changes more than the trace_context of this repository"
      continue
    fi
    if [[ ! -e "${key_id}" ]]; then
      refuse "${repo}" "${m}" "${written}" "the install job could not read the FULLSEND_TRACE_SIGNING_KEY_ID variable of the repository: commit the trace_context only if that variable is $(key_id_of "${repo}" "${written}" 2> /dev/null || echo 'the key ID of its active key')"
      continue
    fi
    # The repository does not hold the block's key: install failed. Keep nothing.
    if [[ "$(key_id_of "${repo}" "${written}" 2> /dev/null)" != "$(< "${key_id}")" ]]; then
      echo "::warning::${m}: no pull request for ${repo}: the repository does not hold the key of its trace_context, so install failed. Commit the block if the install log says so, or run install again."
      {
        echo "### No pull request for \`${repo}\`"
        echo
        echo "Install wrote a \`trace_context\` into \`${m}\`, but the repository does not hold its key: install failed. So the block is not recorded."
        echo
        if has_trace "${repo}" "${work}/base"; then
          echo "- If the log of install says to keep and commit the manifest it wrote, the key may be on the repository: replace the \`trace_context\` of \`${repo}\` with the new block below."
        else
          echo "- If the log of install says to keep and commit the manifest it wrote, the key may be on the repository: add the new block below to the entry of \`${repo}\`."
        fi
        echo "- Otherwise, run install again: with the CLI for a repository with Jira polling (see \"Use the CLI on your machine\" in docs/tasks.md)."
        echo
        if has_trace "${repo}" "${work}/base"; then
          printf 'The current block:\n\n````yaml\n%s\n````\n\n' "$(trace_of "${repo}" "${work}/base")"
        fi
        printf 'The new block:\n\n````yaml\n%s\n````\n' "$(trace_of "${repo}" "${written}")"
      } >> "${summary}"
      continue
    fi
    if has_trace "${repo}" "${work}/base"; then
      refuse "${repo}" "${m}" "${written}" "the entry already had a trace_context, and install replaced it: replace it with the new one"
      continue
    fi
    R="${repo}" W="${written}" yq -i \
      '(.github.repos[] | select(.name == strenv(R)) | .config.trace_context) = (load(strenv(W)) | .github.repos[] | select(.name == strenv(R)) | .config.trace_context)' \
      "${m}"
    taken+=("${repo}")
  done
  [[ ${#taken[@]} -gt 0 ]] || continue

  id=$((id + 1))
  mkdir -p "${RESULT}/${id}"
  cp -- "${m}" "${RESULT}/${id}/manifest.yaml"
  {
    printf 'Records in `%s` the `trace_context` that `fullsend repos install` wrote at the first install of:\n\n' "${m}"
    printf -- '- `%s`\n' "${taken[@]}"
    printf '\nOpened by %s. Merge it soon: until then, install refuses these repositories. The merge starts the Install workflow on them again.\n' "${run_url}"
  } > "${RESULT}/${id}/body.md"
  joined=$(printf '%s, ' "${taken[@]#*/}")
  out=$(jq -c --arg id "${id}" --arg m "${m}" --arg n "${joined%, }" '. + [{id: $id, manifest: $m, names: $n}]' <<< "${out}")
  echo "- \`${m}\`: a pull request records the \`trace_context\` of ${joined%, }." >> "${summary}"
done

if [[ -d "${CHANGES}" ]]; then
  while IFS= read -r -d '' f; do
    if [[ " ${used[*]} " != *" ${f} "* ]]; then
      echo "::error::${f}: no repository of the plan reads this file"
      refused=true
    fi
  done < <(find "${CHANGES}" -mindepth 1 ! -type d -print0)
fi

echo "matrix=${out}" >> "${GITHUB_OUTPUT}"
# After the outputs: the manifests that passed still get their pull request.
[[ "${refused}" == false ]] || exit 1
