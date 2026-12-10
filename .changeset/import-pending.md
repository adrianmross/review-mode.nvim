---
release: minor
---

Queue drafts from outside Neovim. Each session publishes its server address,
and `bin/review-mode-pending <owner/repo> <pr> drafts.json` imports drafts over
`nvim --server`: each is checked against the PR diff (GitHub's commentable
lines) before anything is saved, can be anchored by `match` text instead of a
line number, is refused whole when made against another commit, and shows its
author instead of "you". `api.import_pending`, `api.import_pending_file`,
`api.server_path`.
