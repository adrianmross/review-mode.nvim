---
release: patch
---

`review-mode-pending` no longer hangs on a Neovim held by a prompt: it gives up
after `REVIEW_MODE_PENDING_TIMEOUT` seconds (default 10) with exit 3, and the
request it queued is refused when it finally runs, so nothing lands after the
script said it didn't. The review's start notice now fits the command line,
dropping the base, then the repo, so a long base branch no longer raises the
hit-enter prompt that caused it.
