# hcc-fullsend

**One place to configure [fullsend](https://fullsend.sh) on the HCC repositories, and to keep it up to date.**

[![fullsend release pinned by the hcc-access-and-management manifest](https://img.shields.io/badge/dynamic/yaml?url=https%3A%2F%2Fraw.githubusercontent.com%2FRedHatInsights%2Fhcc-fullsend%2Fmain%2Fmanifests%2Fhcc-access-and-management.yaml&query=%24.github.fullsend_ref&label=fullsend%20in%20hcc-access-and-management&color=0969da)](manifests/hcc-access-and-management.yaml)
[![fullsend release pinned by the hcc-experience-ui manifest](https://img.shields.io/badge/dynamic/yaml?url=https%3A%2F%2Fraw.githubusercontent.com%2FRedHatInsights%2Fhcc-fullsend%2Fmain%2Fmanifests%2Fhcc-experience-ui.yaml&query=%24.github.fullsend_ref&label=fullsend%20in%20hcc-experience-ui&color=0969da)](manifests/hcc-experience-ui.yaml)
[![fullsend release pinned by the hcc-fullsend manifest](https://img.shields.io/badge/dynamic/yaml?url=https%3A%2F%2Fraw.githubusercontent.com%2FRedHatInsights%2Fhcc-fullsend%2Fmain%2Fmanifests%2Fhcc-fullsend.yaml&query=%24.github.fullsend_ref&label=fullsend%20in%20hcc-fullsend&color=0969da)](manifests/hcc-fullsend.yaml)
[![fullsend release pinned by the hcc-integrations manifest](https://img.shields.io/badge/dynamic/yaml?url=https%3A%2F%2Fraw.githubusercontent.com%2FRedHatInsights%2Fhcc-fullsend%2Fmain%2Fmanifests%2Fhcc-integrations.yaml&query=%24.github.fullsend_ref&label=fullsend%20in%20hcc-integrations&color=0969da)](manifests/hcc-integrations.yaml)
[![Status of the Bump workflow](https://img.shields.io/github/actions/workflow/status/RedHatInsights/hcc-fullsend/hcc-fullsend-updater-bump.yml?branch=main&label=bump)](https://github.com/RedHatInsights/hcc-fullsend/actions/workflows/hcc-fullsend-updater-bump.yml)
[![Status of the Install workflow](https://img.shields.io/github/actions/workflow/status/RedHatInsights/hcc-fullsend/hcc-fullsend-updater-install.yml?branch=main&label=install)](https://github.com/RedHatInsights/hcc-fullsend/actions/workflows/hcc-fullsend-updater-install.yml)
[![License: Apache-2.0](https://img.shields.io/github/license/RedHatInsights/hcc-fullsend)](LICENSE)

![How it works, in five steps: Bump, Analyze, Merge, Install, Adopt. The section "How it works" describes each step.](docs/how-it-works.svg)

[fullsend](https://fullsend.sh) runs AI agents on a repository: they triage issues, write code, and review and fix pull requests. This repository holds its setup for the HCC (Hybrid Cloud Console) repositories:

- **Manifests** say how fullsend is set up on each repository. They are the only files you edit.
- **Workflows** apply a manifest to its repositories when it changes, and propose the latest fullsend release in a pull request.

> [!IMPORTANT]
> A manifest is the source of truth. In a listed repository, `.fullsend/config.yaml`, the fullsend workflows and the `FULLSEND_*` variables and secrets are generated from it. Change the manifest here, never those.

This page is about the setup. To work with the agents themselves, read the [fullsend documentation](https://fullsend.sh).

## Start here

New here? Read [How it works](#how-it-works), then [Manifests](#manifests). Here to do something? Pick your task:

| I want to… | Go to |
|---|---|
| Understand a pull request that a bot opened here | [Review a bump pull request](docs/tasks.md#review-a-bump-pull-request) |
| Understand a fullsend pull request that appeared in my repository | [How it works](#how-it-works), step 5 |
| Change how fullsend behaves on a repository | [Change a setting](docs/tasks.md#change-a-setting) |
| Put a new repository under fullsend | [Add a repository](docs/tasks.md#add-a-repository) |
| Bring in another team | [Add a manifest](docs/tasks.md#add-a-manifest) |
| Apply a manifest now, or preview what it would change | [Run the Install workflow by hand](docs/tasks.md#run-the-install-workflow-by-hand) |
| Check for a release now, skip one, or pause the daily check | [Run, skip or pause a bump](docs/tasks.md#run-skip-or-pause-a-bump) |
| Run fullsend from my machine | [Use the CLI on your machine](docs/tasks.md#use-the-cli-on-your-machine) |
| Find out why something failed | [Troubleshooting](docs/troubleshooting.md) |
| Know exactly what each workflow does | [Reference](docs/reference.md) |
| Know how the tokens are protected, or replace a key | [Security](docs/security.md) |

## How it works

1. **Bump.** Every day, the [Bump workflow](.github/workflows/hcc-fullsend-updater-bump.yml) checks the latest fullsend release. Once that release is 3 days old, it opens a pull request for each manifest that is behind, which moves the manifest's pin (`fullsend_ref`). It also posts a **dry-run**: what `fullsend repos install` would do, with nothing written.
2. **Analyze.** The [Analyze workflow](.github/workflows/hcc-fullsend-updater-analysis.yml) gives the release notes, the manifest and the dry-run to a model. The model comments what the release requires in the manifest, what will change, and which new options it brings.
3. **Merge.** The pull request is reviewed, fixed if needed, and merged. A change that you make to a manifest yourself joins here.
4. **Install.** The merge starts the [Install workflow](.github/workflows/hcc-fullsend-updater-install.yml). It runs `fullsend repos install` on each repository whose settings changed, which opens or updates a pull request there. It then comments on that pull request what it changes and what to check before merging. At the first install of a repository, it also opens a pull request here that records the repository's `trace_context` in the manifest.
5. **Adopt.** Each repository approves and merges that pull request, with the help of the comment of step 4. It now runs the new setup.

Steps 3 and 5 are done by people or by agents. No workflow here approves or merges a pull request: each repository decides how its pull requests are approved and merged.

> [!NOTE]
> Step 4 writes the `FULLSEND_*` variables and secrets of a repository at once. Only the files wait for the pull request of step 5.

A real example: [#13](https://github.com/RedHatInsights/hcc-fullsend/pull/13) is a bump pull request with its two comments, and [#14](https://github.com/RedHatInsights/hcc-fullsend/pull/14) is the pull request that install opened after the merge. It is in this repository because this repository is in a manifest too.

## Manifests

A manifest is a YAML file in [`manifests/`](manifests). It lists repositories and says how fullsend is set up on them.

| Manifest | Lists | Reviewed by |
|---|---|---|
| [`hcc-access-and-management.yaml`](manifests/hcc-access-and-management.yaml) | The repositories of the Access & Management team | `@RedHatInsights/crc-access-and-management-committers` |
| [`hcc-experience-ui.yaml`](manifests/hcc-experience-ui.yaml) | The repositories of the Experience UI team | `@RedHatInsights/experience-ui-committers`, `@gwenneg` |
| [`hcc-fullsend.yaml`](manifests/hcc-fullsend.yaml) | This repository. It runs the agent of step 2, and fullsend's triage (`/fs-triage`), code (`/fs-code`), review (`/fs-review`) and fix (`/fs-fix`) agents. | `@RedHatInsights/integrations-admins` |
| [`hcc-integrations.yaml`](manifests/hcc-integrations.yaml) | The repositories of the HCC Integrations team | `@RedHatInsights/integrations-committers` |

```yaml
version: 1

defaults:                     # shared by every repository of this manifest
  inference:
    auth: vertex-wif          # how the agents sign in to the model provider
  config:                     # becomes .fullsend/config.yaml in each repository
    roles: [triage, coder, review, fix]
    agents:
      - name: review
        trigger: …            # when this agent runs

github:
  fullsend_ref: vX.Y.Z        # the pin: the fullsend release these repositories run
  repos:
    - name: RedHatInsights/pdf-generator   # the exact owner/name
      config:                 # the settings of this repository only
        tracker: …            # where its issues live
        inference:
          wif_provider: …     # one per repository
```

The rules:

- **List a repository in one manifest only.** Install refuses a repository that is listed twice.
- **Put shared settings in `defaults`.** An entry holds only what differs for that repository.
- **Repeat `tracker` in full in every entry.** It is replaced as a whole, not merged with `defaults`.
- **Write exact names**, from this organization. Install refuses patterns such as `RedHatInsights/sources-*`, and repositories of another organization.
- **Keep `trace_context`, and never copy it.** Install writes this block into an entry at a first install, and the Install workflow opens a pull request that adds it here. Merge that pull request: install refuses the repository without the block. It belongs to that one repository: install also refuses two entries that share one.
- **Let the Bump workflow move the pin.** It adds a dry-run and an analysis. Move it by hand only on purpose.

fullsend's [repo management guide](https://fullsend.sh/docs/guides/getting-started/repo-management) explains every key.

## Contributing

- **Open a pull request.** [`CODEOWNERS`](.github/CODEOWNERS) picks the reviewers: the owners of a manifest for their manifest, and the admins for everything else.
- **Name it like the others:** `feat: …`, `fix: …` or `chore: …`.
- **Leave the fullsend pins to the workflows.** Dependabot updates the other GitHub Actions every week and skips fullsend on purpose.
- **Keep this page and [`docs/`](docs) true.** When a change makes a sentence wrong, fix it in the same pull request. [`AGENTS.md`](AGENTS.md) tells AI agents to do the same.

## License

[Apache License 2.0](LICENSE)
