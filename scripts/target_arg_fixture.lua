-- fixture: gh pr GLAB_LOG={tmp}/glab.log REVIEW_MODE_GH_ENV_LOG={tmp}/gh-env.log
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

-- a merge-request URL routes the session to GitLab, host included -------------

vim.cmd("ReviewMode https://git.corp.example/group/project/-/merge_requests/7")
wait_for(function()
  return core.state.provider == "gitlab" and core.state.metadata_loaded
end, "a -/merge_requests/ URL did not select the GitLab provider")
assert(core.state.pr == "7", "the MR's iid, got " .. tostring(core.state.pr))
assert(core.state.repo == "group/project", "the URL's project path, got " .. tostring(core.state.repo))
assert(
  require("review_mode.providers.gitlab").host() == "git.corp.example",
  "the URL's host must seed glab, got " .. tostring(require("review_mode.providers.gitlab").host())
)
local glab_log = table.concat(vim.fn.readfile(assert(os.getenv("GLAB_LOG"))), "\n")
assert(
  glab_log:find("mr view 7 --repo https://git.corp.example/group/project", 1, true),
  "glab was not pointed at the URL's host:\n" .. glab_log
)
-- comments are off in this fixture, so ask for the discussions directly to
-- prove `glab api` follows the URL's host too
require("review_mode.providers.gitlab").discussions_async(function() end)
wait_for(function()
  local log = table.concat(vim.fn.readfile(assert(os.getenv("GLAB_LOG"))), "\n")
  return log:find("--hostname git.corp.example", 1, true) ~= nil
end, "glab api was not pointed at the URL's host")

-- a pull URL on an Enterprise host points every gh spawn at it -----------------

vim.cmd("ReviewMode https://ghe.acme.example/owner/repo/pull/123")
wait_for(function()
  return core.state.provider == "github" and core.state.pr == "123" and core.state.metadata_loaded
end, "a pull URL did not select the GitHub provider")
local gh_env = require("review_mode.util").gh_env()
assert(
  gh_env and gh_env.GH_REPO == "ghe.acme.example/owner/repo" and gh_env.GH_HOST == "ghe.acme.example",
  "gh spawns must carry GH_REPO/GH_HOST for the URL's host, got " .. vim.inspect(gh_env)
)
wait_for(function()
  local path = os.getenv("REVIEW_MODE_GH_ENV_LOG")
  return path
    and vim.uv.fs_stat(path)
    and table
      .concat(vim.fn.readfile(path), "\n")
      :find("GH_REPO=ghe.acme.example/owner/repo GH_HOST=ghe.acme.example", 1, true)
end, "no gh spawn saw the Enterprise host")

-- something that is not a target reports and starts nothing ------------------

pcall(vim.cmd, "ReviewMode not-a-target")
assert(
  core.state.pr == "123",
  "an unparsed target must leave the running session alone, got " .. tostring(core.state.pr)
)

harness.done()
