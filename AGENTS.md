# Instructions for AI agents

This file is for agents that change files in this repository. It is not for the analysis agent in `.fullsend/`, and it says nothing about why a manifest setting has its value.

`README.md` and the pages in `docs/` must be true at every commit. When you change anything in this repository:

- **Update them in the same commit.** Search them for every name you touched: a file, workflow, job, input, variable, secret, branch or message. A name often appears in several pages and sections, in the badges and in the layout tree.
- **When the flow changes** (a step added, removed or reordered), update `docs/how-it-works.svg` too. Its five steps and the list in "How it works" must say the same thing. Keep its light and dark styles.
- **In your final message,** say what you changed in these pages, or "Docs checked: no update needed" and why.

## Rules for the text

- **Keep `README.md` short.** It holds what a reader needs to understand the flow and the manifests, and to find the right page. The rest goes in `docs/`: how-tos in `tasks.md`, workflow details in `reference.md`, tokens and keys in `security.md`, failures in `troubleshooting.md`.
- **Only what the code does.** Check each claim against the workflow, script or manifest before you write it.
- **Nothing that goes stale.** Name no fullsend version and list no repositories: use `vX.Y.Z` in examples. So a pin that moves, or a repository added to a manifest, needs no update.
- **Plain, simple English.** Short sentences and common words. Prefer a list or a table to a long paragraph.
- **Markdown only.** No HTML, unless the page needs something that Markdown cannot do: then name the tag and the reason in your final message.
- **Key rotation.** In "Rotating the private keys of the GitHub Apps" (`docs/security.md`), write only what the code of this repository shows: the names of the Apps, environments, secrets and variables, the jobs that use them, and how to check a key with the workflows. The standard GitHub steps to create and delete a key may stay. Add nothing else about the Apps or their keys, such as IDs or who manages them.
