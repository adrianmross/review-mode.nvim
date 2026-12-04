-- fixture: gh
-- fixture: gh pr
-- A checkout's remotes decide what a review anchors to: the remote pointing at
-- the review's repo wins (a canonical upstream beats a fork's origin), then
-- gh's precedence, upstream > github > origin. Run 1 has no GH_REVIEW_* env, so
-- provider detection itself must follow an upstream remote; run 2 seeds a named
-- PR, so base_ref must anchor to the remote whose slug is that repo.
local harness = dofile(
  assert(os.getenv("REVIEW_MODE_PLUGIN_ROOT"), "REVIEW_MODE_PLUGIN_ROOT is required") .. "/scripts/lib/prelude.lua"
)
local wait_for = harness.wait_for

local pr = require("review_mode")
local core = require("review_mode.state")
local providers = require("review_mode.providers")

pr.setup({
  gitsigns = { enabled = false },
  nvim_tree = { enabled = false },
  comments = { enabled = false },
  viewed = { enabled = false },
  auto_open_first_change = false,
})

local function git(args)
  return assert(
    require("review_mode.util").system(vim.list_extend({ "git" }, args)),
    "git " .. table.concat(args, " ") .. " failed"
  )
end

if os.getenv("GH_REVIEW_PR") then
  -- run 2: the review's repo lives on upstream, while origin points at a fork.
  -- The base ref must anchor to upstream, not to origin.
  git({ "remote", "add", "upstream", "https://github.com/owner/repo" })
  git({ "remote", "set-url", "origin", "https://github.com/fork/repo" })
  git({ "update-ref", "refs/remotes/upstream/main", "refs/heads/main" })

  vim.cmd("ReviewMode")
  wait_for(function()
    return core.state.metadata_loaded
  end, "the review did not load")
  assert(core.state.repo == "owner/repo", "the env named the repo, got " .. tostring(core.state.repo))
  assert(
    providers.base_remote(core.state.root, core.state.repo) == "upstream",
    "the remote pointing at the review's repo must win, got "
      .. tostring(providers.base_remote(core.state.root, core.state.repo))
  )
  assert(
    core.base_ref() == "upstream/main",
    "base must anchor to the matching remote, got " .. tostring(core.base_ref())
  )

  -- the configured remote still wins over slug matching
  core.state.config.scm = vim.tbl_deep_extend("force", core.state.config.scm or {}, { base_remote = "origin" })
  assert(
    providers.base_remote(core.state.root, core.state.repo) == "origin",
    "scm.base_remote is the user's word, got " .. tostring(providers.base_remote(core.state.root, core.state.repo))
  )
  core.state.config.scm.base_remote = nil
else
  -- run 1: no named PR, so the remote order decides the provider. An upstream
  -- remote is the repo gh would call the base, so a gitlab upstream makes this
  -- a GitLab review even though origin is a bare path remote.
  git({ "remote", "add", "upstream", "https://gitlab.corp.example/group/project" })
  git({ "update-ref", "refs/remotes/upstream/main", "refs/heads/main" })

  vim.cmd("ReviewMode")
  wait_for(function()
    return core.state.metadata_loaded
  end, "the review did not load")
  assert(
    core.state.provider == "gitlab",
    "an upstream gitlab remote should select the GitLab provider, got " .. tostring(core.state.provider)
  )
  assert(
    providers.base_remote(core.state.root, "unrelated/repo") == "upstream",
    "upstream outranks origin with no repo to match, got "
      .. tostring(providers.base_remote(core.state.root, "unrelated/repo"))
  )
end

harness.done()
