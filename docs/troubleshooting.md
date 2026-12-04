# Troubleshooting

Find what you see in the first column.

## Bump and Analyze

| What you see | Why | What to do |
|---|---|---|
| A bump pull request is a draft. | Its dry-run failed. | Read **Fix the dry-run** in the analysis, push the fix to the branch, then mark the pull request ready. |
| fullsend published a release, and no bump pull request came. | The daily check is off, or has not run yet. Or the pull request for that release was closed without merging. | [Run the Bump workflow by hand](tasks.md#run-skip-or-pause-a-bump). The log of its `poll` job says what it decided for each manifest. |
| A comment says that the pull request "was not refreshed". | A person pushed to the bump pull request, and a newer release is out. | Edit the pull request yourself, or close it to get a new one. |
| A comment says that the release analysis failed. | The Analyze run failed, or the model could not finish. | Run the Analyze workflow again from the checks of the pull request, or read the release notes yourself. |
| My manifest pull request got no analysis. | Analyze runs only for a branch that starts with `fullsend/manifests-bump-`, when a pin moves up. | Nothing: this is expected. |
| Analyze fails at **Resolve fullsend version**. | In the Analyze workflow, the SHA and the `# vX.Y.Z` comment of the `reusable-dispatch.yml@` line do not name the same release. | Make them agree. |

## Install

| What you see | Why | What to do |
|---|---|---|
| Install fails with `install changed manifests/…`. | Install wrote into the manifest. | Open a pull request with the diff shown under **Commit this change** in the run summary. |
| Install fails on a new repository with Jira polling. | The first install needs a Jira token. | Do the first install [with the CLI](tasks.md#use-the-cli-on-your-machine). |
| Install warns `authorization: jira groups_from/accounts_from reads …`. | The manifest names a secret that the Jira poll workflow cannot pass. That list lets nobody in. | Use one of the [four names](tasks.md#change-who-can-start-the-agents-from-jira). |
| An Install run was cancelled while it waited. | A newer run took its place. | [Run the workflow by hand](tasks.md#run-the-install-workflow-by-hand) for the manifest of the cancelled run. |
| Install fails with `… is not listed in the selected manifests`. | A name in the `repos` input is in none of the selected manifests. | Fix the name, or the `manifest` input. |
| Install fails with `globs are not supported`. | An entry name is a pattern. | List each repository by its exact name. |
| A pull request in a repository says "This install PR may be incomplete." | The update of the non-managed files failed after install opened the pull request. | Open the run that the comment links to, fix the cause, and run Install again for that repository before you merge. |

## Jira

| What you see | Why | What to do |
|---|---|---|
| Nobody can start an agent from Jira in one repository. The log of its `fullsend Jira poll` workflow says `… is unset or empty, so it grants no one`. | A Jira account secret is missing or empty in that repository. | [Set the secret](tasks.md#change-who-can-start-the-agents-from-jira). |

## Any workflow

| What you see | Why | What to do |
|---|---|---|
| A job fails at `actions/create-github-app-token`. | The App is not installed on that repository, or it lacks a permission, or the key in the environment is wrong. | Install the App on the repository, or [replace the key](security.md#rotating-the-private-keys-of-the-github-apps). |
| A manual run fails as soon as it reaches an environment. | It was started from a branch other than `main`. | Start it from `main`. |
