-- fixture: gh pr
-- A pull request named on :ReviewMode beats the environment: GH_REVIEW_PR=123
-- is set for this run, and every target below must still resolve its own.
local harness = dofile(
  assert(os.getenv("REVIEW_MODE_PLUGIN_ROOT"), "REVIEW_MODE_PLUGIN_ROOT is required") .. "/scripts/lib/prelude.lua"
)
local wait_for = harness.wait_for

local pr = require("review_mode")
local core = require("review_mode.state")

pr.setup({
  gitsigns = { enabled = false },
  nvim_tree = { enabled = false },
  comments = { enabled = false },
  viewed = { enabled = false },
  auto_open_first_change = false,
})

-- a bare number, pr:<n> and mr:<n> name the pull request ---------------------

vim.cmd("ReviewMode pr:456")
wait_for(function()
  return core.state.metadata_loaded
end, "the review did not load for :ReviewMode pr:456")
assert(core.state.pr == "456", "the target's number won over GH_REVIEW_PR, got " .. tostring(core.state.pr))
assert(core.state.base == "main", "the base came from PR metadata, got " .. tostring(core.state.base))

-- naming another target replaces the running session -------------------------

vim.cmd("ReviewMode 789")
wait_for(function()
  return core.state.pr == "789"
end, "the running session was not replaced by :ReviewMode 789")

-- owner/repo#<n> and a PR URL carry the repository too ------------------------

vim.cmd("ReviewMode owner/repo#321")
wait_for(function()
  return core.state.pr == "321"
end, "repo#n was not parsed")
assert(core.state.repo == "owner/repo", "repo#n must set the repository, got " .. tostring(core.state.repo))

vim.cmd("ReviewMode https://github.com/owner/repo/pull/654")
wait_for(function()
  return core.state.pr == "654"
end, "a PR URL was not parsed")
assert(core.state.repo == "owner/repo", "the URL's repo must be kept, got " .. tostring(core.state.repo))

-- something that is not a target reports and starts nothing ------------------

pcall(vim.cmd, "ReviewMode not-a-target")
assert(
  core.state.pr == "654",
  "an unparsed target must leave the running session alone, got " .. tostring(core.state.pr)
)

harness.done()
