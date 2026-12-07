---
release: minor
---

Clearer review keys. The thread panel's winbar now lists only the keys that act
on the comment under the cursor (pending, yours, someone else's, a suggestion,
or no thread), and `?` lists them all; the pending review buffer and the draft
buffer get the same short list with `?` for the rest. `<leader>rt` goes into the
thread on the cursor line.

Key changes: in the panel `]r` / `[r` now move between threads, as they do in
the code, and `]m` / `[m` between comments (`]]` / `[[` are gone); suggestion
preview moves from `p` to `gp`; `y` copies a comment's link and `o` opens the
comment under the cursor; `e` edits a draft in the pending review buffer; the
local comments buffer resolves with `x` (was `R`), as everywhere else.
