---
release: minor
---

Add `:ReviewModeTreeFilter` to narrow nvim-tree to the changed files (all,
unviewed, viewed or with open threads) and `:ReviewModeGrep` to search only
those files with the picker's own grep, on `<leader>rF` and `<leader>rg`, with
`api.paths`, `api.set_tree_filter` and `api.tree_hides` behind them.
