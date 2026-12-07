---
release: patch
---

`e` and `dd` in the thread panel (and the edit/delete-my-comment actions) now
work on pending comments: `e` opens the draft in the composer and saves it back
to the pending review, `dd` drops it. They used to refuse with "comment not
found in this review". New `api.update_pending(id, body)`.
