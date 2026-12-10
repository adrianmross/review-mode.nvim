-- fixture: gh pr
-- The workspace tab is the review: jumps land in its file window instead of
-- whatever is under the cursor, and losing the tab's last file window ends
-- the session like :ReviewModeStop.
local harness = dofile(
  assert(os.getenv("REVIEW_MODE_PLUGIN_ROOT"), "REVIEW_MODE_PLUGIN_ROOT is required") .. "/scripts/lib/prelude.lua"
)

local wait_for = harness.wait_for

vim.notify = function() end

local pr = require("review_mode")
local api = require("review_mode.api")
local state = require("review_mode.state").state
pr.setup({
  gitsigns = { enabled = false },
  nvim_tree = { enabled = false },
  comments = { enabled = false },
  auto_open_first_change = false,
})
pr.config().mode.workspace = "tab"
pr.start()
wait_for(function()
  return api.is_active() and state.maps_loaded and api.is_changed_file("file.txt")
end, "the review did not load")

-- events settle before the next assert runs: the workspace check is scheduled
-- off WinClosed/TabClosed, so a queueing flag lands after it
local function settle()
  local done = false
  vim.schedule(function()
    done = true
  end)
  wait_for(function()
    return done
  end, "a scheduled callback never ran")
end

local review_tab = state.workspace_tab
assert(review_tab and vim.api.nvim_tabpage_is_valid(review_tab), "the session did not open a workspace tab")
assert(vim.api.nvim_get_current_tabpage() == review_tab, "the session did not focus the workspace tab")

local nav = state.nav_win
assert(nav and vim.api.nvim_win_is_valid(nav), "the workspace tab kept no file window")

-- a special window never receives the jump's :edit
vim.cmd("vsplit")
local scratch_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_buf(scratch_win, vim.api.nvim_create_buf(false, true))
vim.bo[vim.api.nvim_win_get_buf(scratch_win)].buftype = "nofile"
api.goto_file("file.txt", 1)
assert(
  vim.api.nvim_get_current_win() == nav,
  "a jump from a special window edited the wrong window: " .. tostring(vim.api.nvim_get_current_win())
)
assert(vim.api.nvim_win_get_buf(scratch_win) ~= vim.api.nvim_win_get_buf(nav), "the special window lost its buffer")

-- a window the user opened keeps its buffer: the jump goes back to the file window
vim.api.nvim_set_current_win(scratch_win)
vim.cmd.edit("file.txt")
local explicit_buf = vim.api.nvim_win_get_buf(scratch_win)
pr.next_file()
assert(vim.api.nvim_get_current_win() == nav, "the jump did not return to the review's file window")
assert(vim.api.nvim_win_get_buf(scratch_win) == explicit_buf, "the jump replaced an explicit window's buffer")

-- a split closing next to a file window does not end the review
vim.api.nvim_set_current_win(nav)
vim.cmd("vsplit")
vim.cmd("quit")
settle()
assert(api.is_active(), "closing a split next to a file window ended the review")

-- quitting one file window while another stays open keeps the session
vim.api.nvim_set_current_win(scratch_win)
vim.cmd("quit")
settle()
assert(api.is_active(), "closing one of two file windows ended the review")

-- quitting the last file window asks first; "keep" aborts the quit
vim.cmd("vsplit")
local leftover_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_buf(leftover_win, vim.api.nvim_create_buf(false, true))
vim.bo[vim.api.nvim_win_get_buf(leftover_win)].buftype = "nofile"

local confirms = 0
local confirm_answer = 2
vim.fn.confirm = function()
  confirms = confirms + 1
  return confirm_answer
end

vim.api.nvim_set_current_win(nav)
pcall(vim.cmd, "quit") -- "keep" aborts the :q, and the abort surfaces as an error
settle()
assert(confirms == 1, "quitting the review's last window did not ask first")
assert(api.is_active(), "keeping the review still ended the session")
assert(vim.api.nvim_win_is_valid(nav), "keeping the review still closed its window")

-- "stop" lets the quit through; the leftover special window cannot hold a
-- zombie review open
confirm_answer = 1
vim.api.nvim_set_current_win(nav)
vim.cmd("quit")
wait_for(function()
  return not api.is_active()
end, "the session survived losing the workspace's last file window")
assert(confirms == 2, "the accepted quit never asked")
assert(not vim.api.nvim_tabpage_is_valid(review_tab), "losing the review's windows left the workspace tab open")

-- quit_confirm = false asks nothing
pr.config().mode.quit_confirm = false
pr.start()
wait_for(function()
  return api.is_active() and state.maps_loaded
end, "the review did not reload")
review_tab = state.workspace_tab
nav = state.nav_win
vim.api.nvim_set_current_win(nav)
vim.cmd("quit")
wait_for(function()
  return not api.is_active()
end, "the session survived the unconfirmed quit")
assert(confirms == 2, "quit_confirm = false still asked")
assert(not vim.api.nvim_tabpage_is_valid(review_tab), "the unconfirmed quit left the workspace tab open")

-- closing the whole tab also ends the session, and asks nothing
pr.config().mode.quit_confirm = true
pr.start()
wait_for(function()
  return api.is_active() and state.maps_loaded
end, "the review did not reload again")
review_tab = state.workspace_tab
vim.cmd("tabclose!")
wait_for(function()
  return not api.is_active()
end, "the session survived losing its workspace tab")
assert(confirms == 2, "closing the workspace tab asked")

pr.stop()
harness.done()
