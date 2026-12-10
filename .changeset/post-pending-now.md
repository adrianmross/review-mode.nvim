---
release: minor
---

Post one pending comment on its own, without submitting a review: `P` on a
pending comment in the thread panel or the pending review buffer posts it after
a confirmation and drops the draft once GitHub accepts it.
`api.post_pending(id, callback)`.
