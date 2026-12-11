#!/usr/bin/env bash
# Validation script of the hcc-fullsend-updater-guidance agent. Runs on the runner after each
# run of the agent, in the directory of that iteration.
#
# 1. The result matches the schema (validate-output-schema.sh).
# 2. Each line that the result cites is in the clone that the pre-script made: the file exists,
#    and the text is on that line (check-evidence-hcc-fullsend-updater-guidance.py). So the
#    comment never shows a line that is not in the repository. The output says where a misplaced
#    text is: fullsend gives it back to the agent.
# 3. It then writes validated.sha256, next to output/: the SHA-256 of the result, then the pull
#    request and the commit that the pre-script prepared. The agent cannot write there. post.sh
#    publishes only a result with this file, and only on that pull request.
#
# Env: FULLSEND_OUTPUT_SCHEMA, GITHUB_WORKSPACE.
set -euo pipefail

rm -f validated.sha256
"$(dirname "${BASH_SOURCE[0]}")/validate-output-schema.sh"

result="output/agent-result.json"
inputs="${GITHUB_WORKSPACE:?}/.fullsend/inputs/hcc-fullsend-updater-guidance"

# -I: Python does not load modules from the current directory, which holds agent output.
python3 -I "$(dirname "${BASH_SOURCE[0]}")/check-evidence-hcc-fullsend-updater-guidance.py" "${result}" "${inputs}/repo"

# Both values first: a command that fails must leave no file.
hash=$(sha256sum "${result}" | cut -d ' ' -f 1)
made_for=$(jq -r '"\(.repo)#\(.pull_request)@\(.head_sha)"' "${inputs}/context/facts.json")
printf '%s\n%s\n' "${hash}" "${made_for}" > validated.sha256
