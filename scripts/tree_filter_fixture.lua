-- fixture: gh pr
-- Narrowing the file tree and grep to the changed files: api.paths by viewed
-- state, nvim-tree's filters.custom predicate (hides nothing without a filter
-- or a review, keeps a directory while anything in it matches), the filter
-- ending with the review, and the commands.
local harness = dofile(
  assert(os.getenv("REVIEW_MODE_PLUGIN_ROOT"), "REVIEW_MODE_PLUGIN_ROOT is required") .. "/scripts/lib/prelude.lua"
)

local wait_for = harness.wait_for

local notifications = {}
vim.notify = function(message)
  notifications[#notifications + 1] = tostring(message)
end

local pr = require("review_mode")
local api = require("review_mode.api")
local core = require("review_mode.state")
pr.setup({
  gitsigns = { enabled = false },
  nvim_tree = { enabled = false },
  viewed = { enabled = true },
  auto_open_first_change = false,
})
dofile(os.getenv("REVIEW_MODE_PLUGIN_ROOT") .. "/plugin/review-mode.lua")

-- no review yet: nothing is hidden, whatever the filter says
assert(api.tree_hides("/anywhere/at/all") == false, "tree_hides hid a node with no review running")

pr.start()
wait_for(function()
  return core.state.maps_loaded and #api.files() > 0
end, "changed file map did not load")

local all = {}
for _, file in ipairs(api.files()) do
  if file.status ~= "D" then
    all[#all + 1] = file.path
  end
end
assert(#all > 0, "the fixture PR changed no file on disk")
assert(vim.deep_equal(api.paths(), all), "api.paths() is not every changed file: " .. vim.inspect(api.paths()))
assert(vim.deep_equal(api.paths("unviewed"), all), "nothing is viewed yet, so every file is unviewed")
assert(#api.paths("viewed") == 0, "no file is viewed yet")
assert(#api.paths("bogus") == 0, "an unknown filter returned files")

local root = api.root()
local first = all[1]
local function hides(path)
  return api.tree_hides(root .. "/" .. path)
end

-- a filter must be set before anything is hidden
assert(hides(first) == false and hides("nowhere.txt") == false, "tree_hides hid a node with no filter set")

assert(api.set_tree_filter("bogus") == false, "set_tree_filter accepted an unknown filter")
assert(api.tree_filter() == nil, "a rejected filter changed the tree filter")

assert(api.set_tree_filter("all"), "set_tree_filter rejected 'all'")
assert(hides(first) == false, "the changed-files filter hid a changed file")
assert(hides("nowhere.txt") == true, "the changed-files filter kept an unchanged file")
assert(api.tree_hides(root) == false, "the filter hid the root itself")

-- nvim-tree reports real paths; the root may be a symlink to the same directory
local linked = vim.fn.tempname()
vim.uv.fs_symlink(vim.uv.fs_realpath(root), linked)
core.state.root = linked
assert(
  api.tree_hides(vim.uv.fs_realpath(root) .. "/nowhere.txt") == true,
  "tree_hides missed a path under a symlinked root"
)
assert(
  api.tree_hides(vim.uv.fs_realpath(root) .. "/" .. first) == false,
  "tree_hides hid a changed file under a symlinked root"
)
core.state.root = root

api.set_viewed(first, true)
assert(api.set_tree_filter("unviewed"))
assert(hides(first) == true, "the unviewed filter kept a viewed file")
assert(vim.tbl_contains(api.paths("viewed"), first), "api.paths('viewed') missed a viewed file")
assert(not vim.tbl_contains(api.paths("unviewed"), first), "api.paths('unviewed') kept a viewed file")
assert(api.set_tree_filter("viewed"))
assert(hides(first) == false, "the viewed filter hid a viewed file")

-- :ReviewModeTreeFilter and its cycle
vim.cmd("ReviewModeTreeFilter off")
assert(api.tree_filter() == nil, ":ReviewModeTreeFilter off kept the filter")
vim.cmd("ReviewModeTreeFilter")
assert(api.tree_filter() == "all", "the cycle did not start at 'all'")
vim.cmd("ReviewModeTreeFilter")
assert(api.tree_filter() == "unviewed", "the cycle did not go on to 'unviewed'")
vim.cmd("ReviewModeTreeFilter")
assert(api.tree_filter() == "commented", "the cycle did not go on to 'commented'")
vim.cmd("ReviewModeTreeFilter")
assert(api.tree_filter() == nil, "the cycle did not end at off")

-- the filter belongs to the review
assert(api.set_tree_filter("all"))
pr.stop()
assert(api.tree_filter() == nil, "the tree filter outlived the review")
assert(api.tree_hides(root .. "/nowhere.txt") == false, "tree_hides hid a node after the review ended")

harness.done()
