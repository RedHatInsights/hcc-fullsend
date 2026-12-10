# Troubleshooting

Find what you see in the first column.

## Bump and Analyze

| What you see | Why | What to do |
|---|---|---|
| A bump pull request is a draft. | Its dry-run failed. | Read **Fix the dry-run** in the analysis, push the fix to the branch, then mark the pull request ready. |
| fullsend published a release, and no bump pull request came. | The release is less than 3 days old. Or a newer release came out first: each new release restarts the 3 days, and a replaced release is never proposed. Or the daily check is off, or has not run yet. Or the pull request for that release was closed without merging. | [Run the Bump workflow by hand](tasks.md#run-skip-or-pause-a-bump). The log of its `poll` job says what it decided for each manifest. To take a replaced release, move the pin by hand. |
| Bump fails with `the latest fullsend release has an unexpected tag`. | The tag of the latest fullsend release is not `vX.Y.Z`. | Look at the [releases of fullsend](https://github.com/fullsend-ai/fullsend/releases). The workflow works again when the latest release has a regular tag. |
| A comment says that the pull request "was not refreshed". | A person pushed to the bump pull request, and a newer release is out. | Edit the pull request yourself, or close it to get a new one. |
| Bump warns that a branch `moved while this job ran`. | A person pushed to the bump pull request while the run was in progress. Their commit was kept. | Nothing. The pull request is now theirs. |
| Bump warns that a branch `was deleted`. | The bump pull request was merged or closed while the run was in progress, and its branch was deleted. | Nothing. If the manifest is still behind, the next run opens a new pull request. |
| Bump warns that a pull request `is no longer open`. | The bump pull request was closed or merged while the run was in progress, and its branch was kept. | Nothing. If the manifest is still behind, the next run opens a new pull request. |
| Bump fails with `could not move fullsend/manifests-bump-…`. | GitHub refused to move the branch of an open bump pull request, and the workflow saw no push to it. The error of GitHub follows the message. | Run the workflow again. If it fails again, close the pull request to get a new one. |
| Bump fails with `could not read the head commit`. | A call to the GitHub API failed. | Run the workflow again. |
| Bump warns that a manifest `pins vX.Y.Z, which is newer than the latest release`. | The latest fullsend release is older than the pin: a release was withdrawn, or an older line got a new release. | Nothing. The workflow never moves a pin back. A bump comes with the next newer release. |
| The analysis is one block of plain text. | GitHub would have turned a part of it into a mention, or into a link to an issue or a pull request. Or the code in it would not have stayed as the agent wrote it. Or GitHub could not be asked. The first line under the title says which. | Nothing. Read it as it is. |
| A comment says that the release analysis failed. | The Analyze run failed, or the model could not finish. | Run the Analyze workflow again from the checks of the pull request, or read the release notes yourself. |
| My manifest pull request got no analysis. | Analyze runs only for a branch that starts with `fullsend/manifests-bump-`, when a pin moves up. | Nothing: this is expected. |
| Analyze fails at **Resolve fullsend version**. | In the Analyze workflow, the SHA and the `# vX.Y.Z` comment of the `reusable-dispatch.yml@` line do not name the same release. | Make them agree. |

## Install

| What you see | Why | What to do |
|---|---|---|
| Install fails at **Check the manifest changes** with `… is not in a pull request`. | Install wrote something into the manifest that the workflow does not record by itself: a change that is not a new `trace_context` of the repository it installed, a `trace_context` that replaced the one the entry had, or a block whose key ID the `install` job could not read. The error says which. | Read the change shown under **Commit this change** in the run summary. If it is right, make it in the manifest and open a pull request. |
| The run summary says **No pull request for `<repository>`**. | Install wrote a `trace_context` into the manifest, but the repository does not hold its key ID: install failed, as on a missing Jira token. | Fix the cause and run install again on the repository: [with the CLI](tasks.md#use-the-cli-on-your-machine) when it uses Jira polling. If the log of install says to keep and commit the manifest it wrote, put the new block shown in the summary into the entry by hand. |
| Install fails on a repository with `… the repos.yaml entry has no trace_context`. | The pull request that records its `trace_context` is not merged yet. | Merge it. The merge runs install on the repository again. |
| Install fails on a new repository with Jira polling. | The first install needs a Jira token. | Do the first install [with the CLI](tasks.md#use-the-cli-on-your-machine). |
| An Install run was cancelled while it waited. | A newer run took its place. | [Run the workflow by hand](tasks.md#run-the-install-workflow-by-hand) for the manifest of the cancelled run. |
| Install fails with `… is not listed in the selected manifests`. | A name in the `repos` input is in none of the selected manifests. | Fix the name, or the `manifest` input. |
| Install fails with `globs are not supported`. | An entry name is a pattern. | List each repository by its exact name. |
| Install fails with `… is listed 2 times`. | A repository is in two manifests, or twice in one. Names are compared without case. | Remove it from one of them. Then [run the workflow by hand](tasks.md#run-the-install-workflow-by-hand) for the manifests of the failed runs. |
| Install fails with `… is not a repository of …`. | An entry names a repository of another organization. | Fix the name. |
| Install fails with `cannot read manifests/…`. | That manifest is not valid YAML. The plan reads every manifest, to check that a repository is listed once. | Fix that manifest. Then [run the workflow by hand](tasks.md#run-the-install-workflow-by-hand) for the manifests of the failed runs. |
| Install fails with `unexpected output of fullsend agent list`. | The CLI of the pinned release prints its list of agents in a format that [`update-unmanaged.sh`](../.github/scripts/hcc-fullsend-updater-install/update-unmanaged.sh) does not know. | Teach the script the new format. Until then, run the workflow by hand with `update_unmanaged` off, and check the non-managed files by hand: the review guide of that run says it did not update them. |
| A pull request in a repository says "This install PR may be incomplete", or its review guide says "Wait: this pull request may be incomplete." | The update of the non-managed files failed, or did not run although it was on, after install opened the pull request. | Open the run that the comment links to, fix the cause, and run Install again for that repository before you merge. |
| An install pull request has no review guide, and the `Comment the review guide` step of the run shows an error. | The step failed, for example on an error of the GitHub API. It does not fail the install. | Read the error. [Run Install again](tasks.md#run-the-install-workflow-by-hand) for that repository: the comment is posted once per head commit. |

## AI guidance

| What you see | Why | What to do |
|---|---|---|
| An install pull request has a review guide and no AI guidance. | The `HCC_FULLSEND_UPDATER_GUIDANCE_ENABLED` variable is not `true`. Or the Install run has not ended yet: the guidance comes after every install of the run. Or more than 20 pull requests needed guidance: the others get theirs from a later run that takes their repository. Or a person pushed the commit after the run: only a later Install run that takes the repository gives it guidance. | To get it now, [run Install by hand](tasks.md#run-the-install-workflow-by-hand) for that repository. |
| An Install run shows as failed, and every `install` job passed. | The agent failed for a pull request. A job that calls a reusable workflow cannot continue on error, so the `guidance` job fails the run. | Open the `guidance` job to see why. The pull request got a note that the guidance could not be written. |
| An install pull request of an archived repository has no AI guidance. | The install App cannot comment there, so `guidance-plan` skips the repository. | Nothing: this is expected. Close the pull request, or remove the repository from its manifest. |
| An install pull request of a repository that is not public has no AI guidance. | The AI guidance reads public repositories only. `guidance-plan` says `cannot list the pull requests of …` and skips the repository. Its review guide does not say to wait for the guidance. | Nothing: this is expected. |
| A pull request that a person opened, or an install pull request of another branch, has no AI guidance. | The AI guidance takes only the pull requests that the `hcc-fullsend-updater-install` App opened from `fullsend/bump-<tag>` or `fullsend/scaffold-install`. | Nothing: this is expected. |
| A comment says "The AI guidance could not be written for this commit." | The run of the agent failed, or its result was refused 3 times: it did not match the schema, or it cited lines that are not in the repository. Or an agent of the run failed and `guidance-post` could not download the artifact of this one: its log then says `no artifact …`. | Open the run that the comment links to. That commit is not tried again: a new commit of the pull request gets guidance from a later Install run that takes its repository. |
| A `guidance-post` job fails with `every run of the agent passed, but … holds no validated result`. | The artifact of the agent's run did not reach `guidance-post`: its log then says `no artifact …`. Or the artifact does not hold the result, for example because of an `artifacts.by_source` entry: see **Whole run artifacts** in [What the automation needs](reference.md#what-the-automation-needs). | Nothing was posted, so a later run that takes the repository tries that commit again. |
| A `guidance-post` job fails with `the result in … is for …`. | The artifact that `guidance-post` downloaded holds the result of another pull request or commit. | Nothing was posted, so a later run that takes the repository tries that commit again. Start a new run: do not run the jobs of this one again. |
| Install fails in `guidance-plan` with `the reusable-dispatch.yml@ line pins …, which is not …`. | In the Install workflow, the SHA and the `# vX.Y.Z` comment of the `reusable-dispatch.yml@` line do not name the same release. | Make them agree. |
| Each `guidance` job of an Install run has the warning `Could not reconcile orphaned status comment`. | fullsend looks for a status comment on an issue of this repository. The workflow gives it the ID of the pull request of the other repository, which is no issue here: this keeps the jobs of two pull requests apart. | Nothing: this is expected. |
| A `guidance-post` job says `nothing is posted`. | The pull request was closed, or got a new commit, while the agent ran. | Nothing. A new commit gets guidance from a later run that takes its repository. |

## Any workflow

| What you see | Why | What to do |
|---|---|---|
| A job fails at `actions/create-github-app-token`. | The App is not installed on that repository, or it lacks a permission, or the key in the environment is wrong. | Install the App on the repository, or [replace the key](security.md#rotating-the-private-keys-of-the-github-apps). |
| A manual run fails as soon as it reaches an environment. | It was started from a branch other than `main`. | Start it from `main`. |
