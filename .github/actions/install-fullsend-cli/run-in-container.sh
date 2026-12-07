#!/usr/bin/env bash
# Installed as `fullsend` on the PATH by this action: runs the fullsend CLI in a container.
#
# The CLI is third-party code, and the jobs that run it also hold the private key of a GitHub
# App. As a plain process of the job it could read that key from the runner. In the container
# it sees no process and no file of the runner, has no sudo, and gets only:
#   GH_TOKEN           passed on when set. No other variable is.
#   FULLSEND_WRITABLE  the one directory of the current directory that it can read and write,
#                      such as `manifests` or `.fullsend`. Nothing else is mounted.
# What the CLI leaves in that directory is data: never run it, and never follow a symbolic
# link in it.
set -euo pipefail

dir="${FULLSEND_WRITABLE:?set it to the directory the CLI works on}"
# One plain directory, directly in the current directory: a path with `/` or `..`, or a
# symbolic link, could mount something else.
if ! [[ "${dir}" =~ ^[A-Za-z0-9._-]+$ && "${dir}" != . && "${dir}" != .. && -d "${dir}" && ! -L "${dir}" ]]; then
  echo "::error::FULLSEND_WRITABLE must name a directory of ${PWD}: ${dir}" >&2
  exit 1
fi

token=()
if [[ -n "${GH_TOKEN:-}" ]]; then token=(--env GH_TOKEN); fi

# The user of the runner, so that it can read back what the CLI writes. Inside the container
# that user has no rights on the runner: the processes and files of the runner are not there.
exec docker run --rm --pull never \
  --user "$(id -u):$(id -g)" --cap-drop ALL --security-opt no-new-privileges \
  --read-only --tmpfs /tmp --env HOME=/tmp "${token[@]}" \
  --volume "${PWD}/${dir}:/work/${dir}" --workdir /work \
  hcc-fullsend-updater/fullsend-cli "$@"
