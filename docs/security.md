# Security

How the tokens of the workflows are limited, and how to replace the private key of a GitHub App.

[Security model](#security-model) · [Rotating the private keys of the GitHub Apps](#rotating-the-private-keys-of-the-github-apps)

## Security model

The workflows can write to many repositories, so each part gets as little power as it needs.

**One GitHub App per job.** Each App has its own key, kept in its own environment. Each environment is open to the default branch only, so a workflow on another branch cannot read a key.

| GitHub App and its environment (same name) | Used by | What its token can do | Why it is on its own |
|---|---|---|---|
| `hcc-fullsend-updater-dryrun` | Bump, `dryrun` job | Read the listed repositories. It writes nothing. | This job runs the CLI of a release that nobody here has reviewed yet. |
| `hcc-fullsend-updater-bump` | Bump, `pr` job. Install, `manifest-pr` job. | Write contents and pull requests, in this repository only. | These jobs can write here. So they run no CLI, check out nothing, and read the files of the job before them (`dryrun`, `trace-context`) as data. |
| `hcc-fullsend-updater-install` | Install, `install` and `guidance-post` jobs. | `install`: write contents, pull requests, workflows, secrets and variables, in one repository per token. `guidance-post`: write pull requests only, in one repository per token. | It has the most power. So each token covers one repository. The `guidance-post` job asks for the one right that a comment needs: it runs no CLI, checks out only this repository, and reads the result of the agent as data. |

Each environment holds two values: the client ID of its App in a variable, and the private key in a secret. Their names start with `DRYRUN_APP_`, `BUMP_APP_` or `INSTALL_APP_`, and end with `CLIENT_ID` or `PRIVATE_KEY`.

**The other safeguards:**

- **No default permissions.** The Bump, Analyze and Install workflows start with `permissions: {}`, and each job asks for what it needs.
- **Pinned actions.** Actions are pinned to a commit SHA. Dependabot proposes their updates every week.
- **A verified CLI.** The fullsend CLI runs with App tokens. So before they run it, the Bump and Install workflows check the cosign signature of the release's checksums against fullsend's release workflow, then the checksum of the archive.
- **A CLI kept away from the keys.** The jobs that run the CLI also hold the key of an App. So the CLI never runs as a process of the job. It runs in a container, where it finds no process and no file of the runner, and no `sudo`. It gets its token and one directory: `manifests/`, or the `.fullsend/` directory of the repository being installed. The workflows read what it writes there as data.
- **A waiting time for new releases.** The Bump workflow proposes a release once it is 3 days old and still the latest.
- **Signed commits.** The workflows commit through the GitHub API, so GitHub signs their commits.
- **No model key.** The agent signs in to the model provider with the short-lived GitHub identity token of the run (Workload Identity Federation).
- **Pull request content is data.** The Analyze workflow checks out the base branch, never the pull request. It reads the dry-run only from comments posted by the `hcc-fullsend-updater-bump` App, because anyone can comment on a public pull request.
- **A review guide from trusted sources.** The comment that the Install workflow posts in a repository quotes a release analysis only from a comment of fullsend's review App, for the merged commit of a bump pull request. It quotes none that was posted as plain text: such a text still holds mentions and references. Before it quotes a part, it asks GitHub how the part renders, and only links the analysis when GitHub would make a mention or a link to an issue, a pull request or a discussion. It reads this repository with the run's own read-only token, not with an App.
- **AI guidance kept away from the keys.** The Install workflow gives a model the code of a listed repository, which the owners of this repository did not write.
  - The agent runs in a job that holds no App key, in a sandbox: its tools have no network and no GitHub access. The scripts of the agent get a read-only token. The job itself can write to this repository, because the workflow grants it what fullsend's reusable workflow declares. No token of that job covers another repository: fullsend's mint gives a repository a token for itself only.
  - The repository is cloned without a token, and nothing from it runs: Git reads no configuration of the runner there, so no filter runs, and no submodule is fetched. A symbolic link is written as a plain file.
  - The `guidance-post` job publishes only a result that the validation script passed for that pull request and commit, with each cited line found in the clone. It builds the comment from the fields of that result, shows cited lines as code, and treats the prose as the release analysis is treated: no mention, and no link to an issue, a pull request or a discussion.
  - It posts one comment per head commit of a pull request. It posts only on a pull request that the `hcc-fullsend-updater-install` App opened from an install branch, in a repository of a manifest.
- **A push to an open bump pull request is never overwritten.** The Bump workflow replaces a commit only when the `hcc-fullsend-updater-bump` App is its author and GitHub committed and signed it. It moves the branch of an open pull request only if the branch is still at that commit.
- **Checked manifest changes.** The Install workflow opens a pull request with what install wrote into a manifest only when it is a new `trace_context` of the repository it installed, and the repository holds its key. A block whose key is not on the repository gets no pull request. Any other change fails the run, for a person to commit.
- **One manifest per repository.** The Install workflow refuses a repository that is listed more than once, or that belongs to another organization. So the owners of one manifest cannot change the settings of a repository of another manifest.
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
| `hcc-fullsend-updater-dryrun` | [Run the Bump workflow by hand](tasks.md#run-skip-or-pause-a-bump) and keep `dry_run` on. It opens nothing. | The `Dry-run <manifest>` job passes. If that job is skipped, the key was not used, and the log of the `poll` job says why. When the latest release is less than 3 days old, run the workflow again with `min_release_age_days` set to `0`. For any other reason, check the next run where the job is not skipped. |
| `hcc-fullsend-updater-bump` | There is no check without an effect: the key is used only when a bump pull request is opened or refreshed, or when the Install workflow opens a `trace_context` pull request. Check the next run that does one of them. | The `Open the PR for <manifest>` job of that workflow passes. |

Good to know:

- **A wrong key fails the job that uses it,** at its `actions/create-github-app-token` step. Fix the secret and run the workflow again. When the AI guidance is on, a wrong key of `hcc-fullsend-updater-install` also fails the `guidance-post` jobs.
- **When you cannot check a key at once,** keep the old key until the first run that passes, then delete it.
- **If a key may have leaked,** do not wait for a check. Do steps 1, 2 and 4 right away.

> [!WARNING]
> Store a key in the secret of its environment and nowhere else. Never add it as a repository secret: a workflow on any branch can read those. Keep each environment open to the default branch only.

This section covers the three Apps only. The Analyze workflow and the fullsend agents use none of these keys. Of the AI guidance jobs, only `guidance-post` uses one: the key of `hcc-fullsend-updater-install`. The `FULLSEND_*` variables and secrets of a repository are written by `fullsend repos install`.
