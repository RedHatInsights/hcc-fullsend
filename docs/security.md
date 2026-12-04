# Security

How the tokens of the workflows are limited, and how to replace the private key of a GitHub App.

[Security model](#security-model) · [Rotating the private keys of the GitHub Apps](#rotating-the-private-keys-of-the-github-apps)

## Security model

The workflows can write to many repositories, so each part gets as little power as it needs.

**One GitHub App per job.** Each App has its own key, kept in its own environment. Each environment is open to the default branch only, so a workflow on another branch cannot read a key.

| GitHub App and its environment (same name) | Used by | What its token can do | Why it is on its own |
|---|---|---|---|
| `hcc-fullsend-updater-dryrun` | Bump, `dryrun` job | Read the listed repositories. It writes nothing. | This job runs the CLI of a release that nobody here has reviewed yet. |
| `hcc-fullsend-updater-bump` | Bump, `pr` job | Write contents and pull requests, in this repository only. | This job can write here. So it runs no CLI, checks out nothing, and reads the files of the `dryrun` job as data. |
| `hcc-fullsend-updater-install` | Install, `install` job | Write contents, pull requests, workflows, secrets and variables, in one repository per token. | It has the most power. So each token covers one repository, and no other workflow uses this App. |

Each environment holds two values: the client ID of its App in a variable, and the private key in a secret. Their names start with `DRYRUN_APP_`, `BUMP_APP_` or `INSTALL_APP_`, and end with `CLIENT_ID` or `PRIVATE_KEY`.

**The other safeguards:**

- **No default permissions.** The Bump, Analyze and Install workflows start with `permissions: {}`, and each job asks for what it needs.
- **Pinned actions.** Actions are pinned to a commit SHA. Dependabot proposes their updates every week.
- **A verified CLI.** The fullsend CLI runs with App tokens. So before they run it, the Bump and Install workflows check the cosign signature of the release's checksums against fullsend's release workflow, then the checksum of the archive.
- **Signed commits.** The workflows commit through the GitHub API, so GitHub signs their commits.
- **No model key.** The agent signs in to the model provider with the short-lived GitHub identity token of the run (Workload Identity Federation).
- **Pull request content is data.** The Analyze workflow checks out the base branch, never the pull request. It reads the dry-run only from comments posted by a bot, because anyone can comment on a public pull request.
- **Checked names.** Manifest paths, repository names and release tags are checked against strict patterns before they reach a command.

## Rotating the private keys of the GitHub Apps

Each of the three Apps has a private key, stored in this repository as an environment secret. A job reads the key each time it runs to create a new token, and no token is kept. So to rotate a key, you replace one secret. No file of this repository changes, and nothing needs a restart.

| GitHub App and its environment (same name) | Secret to replace |
|---|---|
| `hcc-fullsend-updater-dryrun` | `DRYRUN_APP_PRIVATE_KEY` |
| `hcc-fullsend-updater-bump` | `BUMP_APP_PRIVATE_KEY` |
| `hcc-fullsend-updater-install` | `INSTALL_APP_PRIVATE_KEY` |

You need the right to manage the App on GitHub, and the right to edit the environments of this repository.

Rotate one App at a time:

1. **Create a new key.** On the settings page of the App on GitHub, generate a new private key. GitHub downloads it as a `.pem` file. The old key still works, so nothing breaks yet. See [Managing private keys for GitHub Apps](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/managing-private-keys-for-github-apps).
2. **Replace the secret.** In **Settings → Environments**, open the environment of the App and update its `…_APP_PRIVATE_KEY` secret with the whole content of the `.pem` file. Or use `gh`:

   ```bash
   gh secret set INSTALL_APP_PRIVATE_KEY \
     --repo RedHatInsights/hcc-fullsend \
     --env hcc-fullsend-updater-install < new-key.pem
   ```

   Leave the `…_APP_CLIENT_ID` variable as it is. It names the App, not the key.
3. **Check the new key.** See the table below.
4. **Delete the old key** on the settings page of the App, then delete the `.pem` file from your machine.

How to check each key:

| App | Check | The key works when |
|---|---|---|
| `hcc-fullsend-updater-install` | [Run the Install workflow by hand](tasks.md#run-the-install-workflow-by-hand) with `dry_run` on and one repository in `repos`. It writes nothing. | The `Install <repository>` job passes. |
| `hcc-fullsend-updater-dryrun` | [Run the Bump workflow by hand](tasks.md#run-skip-or-pause-a-bump) and keep `dry_run` on. It opens nothing. | The `Dry-run <manifest>` job passes. If that job is skipped, no bump is waiting and the key was not used: check the first run after the next fullsend release. |
| `hcc-fullsend-updater-bump` | There is no check without an effect: the key is used only when a bump pull request is opened or refreshed. Check the next run that does it. | The `Open the PR for <manifest>` job passes. |

Good to know:

- **A wrong key fails the job that uses it,** at its `actions/create-github-app-token` step. Nothing else is harmed. Fix the secret and run the workflow again.
- **When you cannot check a key at once,** keep the old key until the first run that passes, then delete it.
- **If a key may have leaked,** do not wait for a check. Do steps 1, 2 and 4 right away.

> [!WARNING]
> Store a key in the secret of its environment and nowhere else. Never add it as a repository secret: a workflow on any branch can read those. Keep each environment open to the default branch only.

This section covers the three Apps only. The Analyze workflow and the fullsend agents use none of these keys. The `FULLSEND_*` variables and secrets of a repository are written by `fullsend repos install`, except the [Jira account secrets](tasks.md#change-who-can-start-the-agents-from-jira), which are set by hand.
