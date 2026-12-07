-- Which forge the review talks to.
--
-- GitHub is the default and its code stays where it always was. GitLab support
-- lives in review_mode.providers.gitlab, and the few places that reach a forge
-- (metadata, loading comments, posting, replying, resolving) branch to it when
-- state.provider is "gitlab".
--
-- "local" is the third: no forge at all, refs and comments both come off disk.
-- See review_mode.providers.local.
local M = {}

local core = require("review_mode.state")
local util = require("review_mode.util")

local state = core.state
local scm = require("review_mode.scm")

function M.project_config(root)
  local config = vim.deepcopy(state.config.scm or {})
  local project = (config.projects or {})[root]
  config.projects = nil
  config = vim.tbl_deep_extend("force", config, project or {})
  if project and project.args then
    config.args = vim.deepcopy(project.args)
  end
  return config
end

function M.configure(root, name)
  local config = M.project_config(root)
  config.provider = name
  state.scm, state.external_provider = config, nil
  if name == "github" or name == "gitlab" or name == "local" then
    return true
  end
  local selected, provider = scm.resolve(config, root)
  if not selected then
    return nil, provider
  end
  state.scm, state.external_provider = selected, provider
  return true
end

function M.context()
  local generation = state.generation
  local config, provider = state.scm, state.external_provider
  local function command(args)
    return scm.command(config, provider, args)
  end
  local function decode(text)
    local ok, value = pcall(vim.json.decode, text)
    if not ok then
      return nil, "Failed to decode SCM JSON"
    end
    return value
  end
  return {
    root = state.root,
    config = config,
    repo = state.repo,
    pr = state.pr,
    head = state.head,
    system = util.system,
    json_sync = function(args)
      local out, err = util.system(command(args))
      if not out then
        return nil, err
      end
      return decode(out)
    end,
    json = function(args, callback)
      util.system_async(command(args), {}, function(out, err)
        if not core.is_current(generation) then
          return
        end
        if not out then
          callback(nil, err)
          return
        end
        local value, decode_err = decode(out)
        callback(value, decode_err)
      end)
    end,
  }
end

function M.external_write(method, args, callback)
  local provider = state.external_provider
  local result, err = provider[method](M.context(), unpack(args))
  if result then
    require("review_mode.github").load_comments_async({ force = true })
  end
  if callback then
    callback(result ~= nil, err)
  end
  if not result then
    vim.notify("Review Mode: " .. tostring(err), vim.log.levels.WARN)
  end
  return result ~= nil
end

--- The host of a git remote URL: https://, ssh:// and scp-style git@host:path.
function M.remote_host(url)
  local rest = tostring(url or ""):gsub("^[%w+.-]+://", ""):gsub("^[^@/]*@", "")
  local host = rest:match("^([^/:]+)")
  return host and host:lower() or nil
end

--- owner/repo of a remote URL (https, ssh:// or scp-style), lowercased.
function M.remote_slug(url)
  local path = tostring(url or ""):match("^[%w+.-]+://[^/]+/(.+)$") or tostring(url or ""):match("^[^/]+:(.+)$")
  return path and path:gsub("/$", ""):gsub("%.git$", ""):lower()
end

local function read_remotes(root)
  local out = util.system({ "git", "remote", "-v" }, { cwd = root }) or ""
  local remotes = {}
  for name, url in out:gmatch("(%S+)%s+(%S+)%s+%(fetch%)") do
    remotes[name] = { url = url, host = M.remote_host(url), slug = M.remote_slug(url) }
  end
  return remotes
end

--- Remotes by name: { url, host, slug } each, from their fetch urls. Read once
--- per session while a review runs, since base_ref asks per file op and
--- remotes do not move mid-review. Outside one, callers probe (provider
--- selection, the inbox, checkout) after remotes may have just changed.
local remotes_cache = {}
function M.remotes(root)
  if not state.active then
    return read_remotes(root)
  end
  local key = tostring(root) .. "\n" .. tostring(state.generation)
  if remotes_cache.key == key then
    return remotes_cache.map
  end
  local remotes = read_remotes(root)
  remotes_cache = { key = key, map = remotes }
  return remotes
end

-- the order gh prefers a base repo's remote in: upstream, github, origin
local remote_precedence = { "upstream", "github", "origin" }

--- The remote a review anchors to: the configured scm.base_remote first, then
--- the remote whose slug is the review's repo (a canonical upstream beats a
--- fork's origin without any configuration), then gh's precedence. `repo` is
--- the session's repository as an owner/repo slug, known or not.
function M.base_remote(root, repo)
  local configured = M.project_config(root).base_remote
  if configured then
    return configured
  end
  repo = repo or state.repo
  local remotes = M.remotes(root)
  if repo then
    for name, remote in pairs(remotes) do
      if remote.slug == repo:lower() then
        return name
      end
    end
  end
  for _, name in ipairs(remote_precedence) do
    if remotes[name] then
      return name
    end
  end
  local names = vim.tbl_keys(remotes)
  table.sort(names)
  return names[1]
end

--- The fetch url of the remote base_remote picks, or nil with no remotes.
function M.base_remote_url(root, repo)
  local name = M.base_remote(root, repo)
  local remote = name and M.remotes(root)[name]
  return remote and remote.url or nil
end

--- "gitlab" when the remote is on gitlab.com, a host with gitlab in its name, or
--- one of `hosts` (self-hosted instances); "github" otherwise.
function M.detect(url, hosts)
  local host = M.remote_host(url)
  if not host then
    return "github"
  end
  if host:find("gitlab", 1, true) then
    return "gitlab"
  end
  for _, candidate in ipairs(hosts or {}) do
    if M.remote_host(candidate) == host or tostring(candidate):lower() == host then
      return "gitlab"
    end
  end
  return "github"
end

--- Pick the provider for a review starting in `root`. `repo` is a named
--- target's repository: a remote pointing at it decides the forge over
--- precedence guesses.
function M.select(root, repo)
  local project = M.project_config(root)
  if project.provider then
    return project.provider
  end
  local configured = state.config.provider
  if configured == "github" or configured == "gitlab" or configured == "local" then
    return configured
  end
  -- a launcher's handoff says which forge it came from
  if util.env_value("GL_REVIEW_MR") then
    return "gitlab"
  end
  if util.env_value("GH_REVIEW_PR") then
    return "github"
  end
  local url = M.base_remote_url(root, repo or util.env_value("GH_REVIEW_REPO") or util.env_value("GL_REVIEW_REPO"))
  -- no remote, no forge to ask: review the local refs instead of failing on gh
  if not url then
    return "local"
  end
  return M.detect(url, state.config.gitlab_hosts)
end

-- What each forge's CLI says when there is nothing to review, matched narrowly
-- (see is_no_pr).
local no_pr_answers = {
  -- gh pr view on a branch without a PR
  "no pull requests found",
  -- glab mr view on a branch without an MR (glab's mrutils)
  "no open merge request available for",
  -- gh on a remote that is no GitHub host at all (Gitea, Bitbucket, Codeberg):
  -- there is no forge to ask, so the local refs are all there is
  "point to a known GitHub host",
}

--- True when a forge answered that the branch has no PR, as opposed to failing.
---
--- Both come back from `gh pr view` (or `glab mr view`) as exit 1, so the
--- wording is the only signal. That is the point of matching it narrowly: a
--- network error, an expired token or a rate limit must stay an error, because
--- falling back on one would quietly review a branch that does have a PR, minus
--- its comments.
function M.is_no_pr(err)
  if type(err) ~= "string" then
    return false
  end
  for _, answer in ipairs(no_pr_answers) do
    if err:find(answer, 1, true) then
      return true
    end
  end
  return false
end

-- how each non-GitHub provider finishes "X is not supported ..."
local unsupported_targets = { gitlab = "on GitLab yet", ["local"] = "in a local review" }

--- The error for a GitHub-only feature used against another provider. Notifies,
--- calls `callback(false, err)` when given, and returns the message.
function M.unsupported(feature, callback)
  local err = string.format("%s is not supported %s", feature, unsupported_targets[state.provider] or "here")
  vim.notify("Review Mode: " .. err, vim.log.levels.WARN)
  if callback then
    callback(false, err)
  end
  return err
end

return M
