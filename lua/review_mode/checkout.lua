-- Review a PR without checking it out.
--
-- The PR head is fetched into a private ref and given a detached worktree of
-- its own under stdpath("cache"). The files are real files on disk, so LSP and
-- the rest of the ordinary-buffers model keep working, while the user's own
-- checkout, branch and working tree are never touched.
--
-- Safety rule for everything below: commits made in a review tree would live
-- on nothing but a detached HEAD, so they are pinned to
-- refs/review-mode/local/pr-<n> the moment they are seen — no update or
-- removal can orphan them. Uncommitted changes are never touched without an
-- explicit choice: when the PR head moves, the user picks between keeping the
-- tree as-is, updating it with the work (stash + rebase --onto), or resetting
-- it to the new head.
local M = {}

local core = require("review_mode.state")
local util = require("review_mode.util")
local hooks = require("review_mode.hooks")

--- Accepts 123, "#123", or a PR URL on any host (github.com or GitHub
--- Enterprise). Returns pr, repo (repo from the URL unless one was given) and
--- the URL's host.
function M.parse_target(target, repo)
  target = vim.trim(tostring(target or ""))
  local host, url_repo, number = target:match("^https?://([^/]+)/([^/]+/[^/]+)/pull/(%d+)")
  if number then
    return number, repo or url_repo, host
  end
  return target:match("^#?(%d+)$"), repo
end

function M.base_dir()
  return vim.fs.joinpath(vim.fn.stdpath("cache"), "review-mode", "worktrees")
end

function M.ref(pr)
  return "refs/review-mode/pr/" .. pr
end

--- Where the PR's base branch is fetched to: next to the head, and never a
--- remote-tracking branch, since the base repo need not be any remote.
function M.base_ref(pr)
  return "refs/review-mode/base/" .. pr
end

--- Commits made in a review tree live on a detached HEAD: removing or moving
--- the tree would orphan them. They get pinned here first, so the work always
--- has a name (it can be pushed later with
--- `git push <remote> refs/review-mode/local/pr-<n>:<branch>`).
function M.local_ref(pr)
  return "refs/review-mode/local/pr-" .. pr
end

-- the shared .git of a clone (the main one, for a linked worktree too)
local function common_dir(path)
  local dir = util.system({ "git", "rev-parse", "--path-format=absolute", "--git-common-dir" }, { cwd = path })
  return dir and (vim.uv.fs_realpath(dir) or dir)
end

--- The default tree for a PR: per repo, and per local clone, so two clones of
--- one repo never share (or reuse) each other's tree.
function M.default_path(root, repo, pr)
  local clone = vim.fn.sha256(common_dir(root) or root):sub(1, 8)
  return vim.fs.joinpath(M.base_dir(), (repo:gsub("[/:]", "_")) .. "-" .. clone, "pr-" .. pr)
end

-- owner/repo of a remote URL (https, ssh:// or scp-style), lowercased
local function remote_slug(url)
  return require("review_mode.providers").remote_slug(url)
end

-- The base repo to fetch from: a remote that already points at it (so its
-- auth, ssh or not, keeps working), else its web URL.
local function fetch_source(root, host, repo)
  local remotes = util.system({ "git", "config", "--get-regexp", "^remote\\..*\\.url$" }, { cwd = root }) or ""
  local providers = require("review_mode.providers")
  for url in remotes:gmatch("%.url ([^\n]+)") do
    if providers.remote_host(url) == host:lower() and remote_slug(url) == repo:lower() then
      return url
    end
  end
  return string.format("https://%s/%s", host, repo)
end

local function realpath(path)
  return vim.uv.fs_realpath(path) or path
end

-- sync status check; nil means git failed, {} means clean, otherwise
-- { uncommitted = <porcelain>, commits = <log>, pinned = <ref|nil> }: what is
-- uncommitted, plus commits reachable from HEAD but from none of `refs` and no
-- branch, tag or remote. Those get pinned under `pin` on the spot so nothing
-- below can orphan them.
local function dirty_status(path, refs, pin)
  local status = util.system({ "git", "status", "--porcelain" }, { cwd = path })
  if status == nil then
    return nil
  end
  -- on a branch, a tag or a remote, a commit outlives the tree; only commits on
  -- nothing but this detached HEAD would be orphaned
  local args = { "git", "log", "--oneline", "HEAD", "--not", "--branches", "--tags", "--remotes" }
  local commits = util.system(vim.list_extend(args, refs), { cwd = path })
  if commits == nil then
    return nil
  end
  if commits ~= "" and pin then
    util.system({ "git", "update-ref", pin, "HEAD" }, { cwd = path })
  end
  if status == "" and commits == "" then
    return {}
  end
  return {
    uncommitted = status ~= "" and status or nil,
    commits = commits ~= "" and commits or nil,
    pinned = commits ~= "" and pin or nil,
  }
end

local function dirty_description(status)
  local parts = {}
  if status.uncommitted then
    parts[#parts + 1] = "uncommitted changes\n" .. status.uncommitted
  end
  if status.commits then
    parts[#parts + 1] = "local commits"
      .. (status.pinned and (" (kept at " .. status.pinned .. ")") or " that are on no branch or remote")
      .. "\n"
      .. status.commits
  end
  return table.concat(parts, "\n")
end

-- run one command inside the coroutine, resuming when it finishes
local function await(args, cwd)
  local co = coroutine.running()
  util.system_async(args, { cwd = cwd }, function(out, err)
    local ok, failure = coroutine.resume(co, out, err)
    if not ok then
      error(failure)
    end
  end)
  return coroutine.yield()
end

-- vim.ui.select inside the coroutine: resumes with the picked item or nil on
-- dismiss. The select call itself is scheduled because some implementations
-- (nvim's builtin) invoke the callback synchronously — resuming a still
-- running coroutine would crash.
local function await_select(items, prompt)
  local co = coroutine.running()
  vim.schedule(function()
    vim.ui.select(items, { prompt = prompt }, function(choice)
      local ok, failure = coroutine.resume(co, choice)
      if not ok then
        error(failure)
      end
    end)
  end)
  return coroutine.yield()
end

-- Move a dirty review tree to the fetched head while keeping its work:
-- uncommitted state goes through a stash, local commits are replayed with
-- rebase --onto (detached HEADs rebase fine). On any failure the tree is put
-- back the way it was — work is never lost here.
local function update_keeping_work(path, ctx, status)
  local stashed = false
  if status.uncommitted then
    local _, err = await({ "git", "stash", "push", "--include-untracked", "-m", "review-mode" }, path)
    if err then
      return nil, err
    end
    stashed = true
  end

  local move_err
  if status.commits then
    -- the tree was last checked out at ctx.prior: replay what it added since
    local upstream = ctx.prior or await({ "git", "merge-base", "HEAD", ctx.ref }, path)
    if upstream then
      _, move_err = await({ "git", "rebase", "--quiet", "--onto", ctx.ref, upstream }, path)
      if move_err then
        await({ "git", "rebase", "--abort" }, path)
      else
        await({ "git", "update-ref", M.local_ref(ctx.pr), "HEAD" }, path)
      end
    else
      move_err = "no common history to rebase the local commits on"
    end
  else
    _, move_err = await({ "git", "checkout", "--quiet", "--detach", ctx.ref }, path)
  end
  if move_err then
    if stashed then
      await({ "git", "stash", "pop", "--quiet" }, path)
    end
    return nil, move_err
  end

  if stashed then
    local _, pop_err = await({ "git", "stash", "pop", "--quiet" }, path)
    if pop_err then
      vim.notify(
        "Review Mode: "
          .. path
          .. " updated, but restoring the stashed changes failed — kept in the stash\n"
          .. pop_err,
        vim.log.levels.WARN
      )
    end
  end
  return true
end

local function default_worktree(ctx)
  local path = ctx.default_path
  if vim.uv.fs_stat(path) then
    -- only ever reuse a tree of this clone: another's has other refs and work
    local owner = common_dir(path)
    if owner ~= common_dir(ctx.root) then
      return nil, string.format("%s belongs to another clone (%s), not reusing it", path, owner or "not a git worktree")
    end
    -- the PR head it was last checked out at (ctx.prior) counts as the PR's own
    -- history, so a force-push alone does not make it look like local work
    local status = dirty_status(path, { ctx.ref, ctx.prior }, M.local_ref(ctx.pr))
    if status == nil then
      return nil, "could not read status of " .. path
    end
    if status.uncommitted or status.commits then
      -- HEAD already contains the fetched head (as-is choice, or local work
      -- already rebased on it): nothing to move it to — reuse and say what is
      -- in there. Otherwise offer to update or reset, because the tree is
      -- behind (or has diverged from) the PR's current head.
      local _, ancestor_err = await({ "git", "merge-base", "--is-ancestor", ctx.ref, "HEAD" }, path)
      if ancestor_err == nil then
        vim.notify("Review Mode: " .. path .. " has " .. dirty_description(status), vim.log.levels.WARN)
        return { path = path, reused = true, dirty = true }
      end
      local choice = await_select(
        { "Review it as-is", "Update to the new PR head, keep my work", "Reset to the new PR head (discard my work)" },
        path .. " has local work, and the PR head moved:\n" .. dirty_description(status)
      )
      if choice == "Update to the new PR head, keep my work" then
        local ok, err = update_keeping_work(path, ctx, status)
        if not ok then
          vim.notify("Review Mode: " .. err .. "\nreviewing it as-is", vim.log.levels.ERROR)
        end
        return { path = path, reused = true, dirty = true }
      end
      if choice == "Reset to the new PR head (discard my work)" then
        local note = status.pinned and ("\nlocal commits stay at " .. status.pinned) or ""
        if vim.fn.confirm("Discard the uncommitted work in " .. path .. "?" .. note, "&Discard\n&Cancel", 2) ~= 1 then
          return { path = path, reused = true, dirty = true }
        end
        local _, err = await({ "git", "reset", "--quiet", "--hard", ctx.ref }, path)
        if not err then
          _, err = await({ "git", "clean", "-fd", "--quiet" }, path)
        end
        if err then
          return nil, err
        end
        return { path = path, reused = true }
      end
      -- "Review it as-is" or dismissed
      return { path = path, reused = true, dirty = true }
    end
    local _, err = await({ "git", "checkout", "--quiet", "--detach", ctx.ref }, path)
    if err then
      return nil, err
    end
    return { path = path, reused = true }
  end

  vim.fn.mkdir(vim.fs.dirname(path), "p")
  -- a tree deleted by hand leaves its registration behind and blocks the add
  await({ "git", "worktree", "prune" }, ctx.root)
  local _, err = await({ "git", "worktree", "add", "--detach", path, ctx.ref }, ctx.root)
  if err then
    return nil, err
  end
  return { path = path }
end

--- Fetch a PR and get a worktree for it. callback(result, err) where result is
--- { path, repo, pr, base, base_ref, head, ref, reused, dirty }.
---
--- opts.pr    number or URL (any GitHub host)
--- opts.repo  "owner/repo" or "host/owner/repo" (optional; defaults to the
---            repo `gh` sees from root)
--- opts.root  the local clone to fetch into (defaults to the cwd's repo)
function M.prepare(opts, callback)
  opts = opts or {}
  local root = opts.root or util.repo_root()
  if not root then
    return callback(nil, "not in a git repository")
  end
  local provider = require("review_mode.providers").select(root)
  if provider ~= "github" then
    return callback(
      nil,
      provider == "gitlab" and "Reviewing in a separate checkout is not supported on GitLab yet"
        or "Reviewing in a separate checkout currently requires the GitHub provider"
    )
  end
  coroutine.wrap(function()
    local pr, repo, host = M.parse_target(opts.pr, opts.repo)
    if not pr then
      return callback(nil, "expected a PR number or URL, got " .. tostring(opts.pr))
    end

    local view = { "gh", "pr", "view", pr, "--json", "number,headRefOid,baseRefName,url" }
    if repo then
      -- gh reads HOST/OWNER/REPO, so an Enterprise URL asks its own host
      -- (a repo given as host/owner/repo already names its host)
      local qualified = repo:match("^[^/]+/[^/]+/[^/]+$") and repo or (host and (host .. "/" .. repo) or repo)
      vim.list_extend(view, { "--repo", qualified })
    end
    local out, err = await(view, root)
    local ok, meta = pcall(vim.json.decode, out or "")
    if not ok or type(meta) ~= "table" then
      return callback(nil, err or "could not decode gh pr view output")
    end
    -- the PR's own URL names the repo it lives in, which is where to fetch from
    host, repo = tostring(meta.url or ""):match("^https?://([^/]+)/([^/]+/[^/]+)/pull/%d+")
    if not repo or type(meta.headRefOid) ~= "string" then
      return callback(nil, "gh pr view did not return the PR's url and head")
    end
    local base = meta.baseRefName or "main"
    local ref, base_ref = M.ref(pr), M.base_ref(pr)

    -- where the PR head was before this fetch moves it (see default_worktree)
    local prior = util.system({ "git", "rev-parse", "--verify", "--quiet", ref }, { cwd = root })

    -- pull/<n>/head exists on the base repo for fork PRs too; "+" follows
    -- force-pushes. The base repo, not origin: origin may be a fork, or another
    -- repo altogether when the PR came from the inbox or a URL.
    err = select(
      2,
      await({
        "git",
        "fetch",
        "--quiet",
        fetch_source(root, host, repo),
        "+refs/pull/" .. pr .. "/head:" .. ref,
        "+refs/heads/" .. base .. ":" .. base_ref,
      }, root)
    )
    if err then
      return callback(nil, err)
    end
    local head = await({ "git", "rev-parse", ref }, root)
    if head ~= meta.headRefOid then
      return callback(
        nil,
        string.format("fetched %s for %s#%s, but its head is %s: not reviewing it", head, repo, pr, meta.headRefOid)
      )
    end

    local ctx = {
      repo = repo,
      pr = pr,
      head = head,
      base = base,
      ref = ref,
      root = root,
      prior = prior,
      default_path = M.default_path(root, repo, pr),
    }

    local result
    local path = hooks.resolve("prepare_checkout", ctx, nil)
    if path ~= nil then
      result = { path = path }
    else
      result, err = default_worktree(ctx)
      if not result then
        return callback(nil, err)
      end
    end

    result =
      vim.tbl_extend("keep", result, { repo = repo, pr = pr, base = base, base_ref = base_ref, head = head, ref = ref })
    hooks.emit("checkout_ready", { path = result.path, pr = pr, head = head, repo = repo })
    callback(result, nil)
  end)()
end

--- Remove review worktrees under base_dir() (optionally only one PR's), after
--- a confirmation. Dirty trees and the tree the current review is rooted in
--- are refused and listed. Worktrees made by a prepare_checkout hook live
--- elsewhere and belong to whatever made them.
function M.clean(pr)
  if pr ~= nil then
    local number = M.parse_target(pr)
    if not number then
      vim.notify("Review Mode: expected a PR number or URL, got " .. tostring(pr), vim.log.levels.ERROR)
      return
    end
    pr = number
  end
  local root = util.repo_root()
  local list = root and util.system({ "git", "worktree", "list", "--porcelain" }, { cwd = root })
  if not list then
    vim.notify("Review Mode: not in a git repository", vim.log.levels.ERROR)
    return
  end

  local base = realpath(M.base_dir()) .. "/"
  local session_root = core.state.active and core.state.root and realpath(core.state.root)
  local removable, refused = {}, {}
  for path in list:gmatch("worktree ([^\n]+)") do
    local gone = not vim.uv.fs_stat(path)
    -- a gone tree has no realpath of its own, but its parent usually still does
    local real = gone and vim.fs.joinpath(realpath(vim.fs.dirname(path)), vim.fs.basename(path)) or realpath(path)
    local name = vim.fs.basename(real)
    local ours = vim.startswith(real, base) and (not pr or name == "pr-" .. pr)
    if ours and gone then
      -- deleted by hand: no status to read, and git keeps only its registration
      refused[#refused + 1] = real .. ": prunable, the directory is gone (`git worktree prune` clears it)"
    elseif ours then
      local number = name:match("^pr%-(%d+)$")
      -- a tree whose name does not say which PR it holds excludes no PR ref, so
      -- any commit on nothing but its HEAD still counts (excluding "HEAD" here
      -- would exclude the very commits at risk)
      local status = dirty_status(real, number and { M.ref(number) } or {}, number and M.local_ref(number))
      if real == session_root then
        refused[#refused + 1] = real .. ": the current review is using it (:ReviewModeStop first)"
      elseif status == nil or status.uncommitted then
        refused[#refused + 1] = real .. ": " .. (status and dirty_description(status) or "status unavailable")
      elseif status.commits and not status.pinned then
        refused[#refused + 1] = real .. ": " .. dirty_description(status)
      else
        -- only pinned local commits: the work keeps its ref, the tree can go
        removable[#removable + 1] = {
          path = real,
          note = status.pinned and ("  (local commits kept at " .. status.pinned .. ")") or "",
        }
      end
    end
  end

  if #refused > 0 then
    vim.notify("Review Mode: not removing\n" .. table.concat(refused, "\n"), vim.log.levels.WARN)
  end
  if #removable == 0 then
    vim.notify("Review Mode: no clean review worktrees to remove")
    return
  end

  local prompt = "Remove review worktrees?\n"
    .. table.concat(
      vim.tbl_map(function(entry)
        return entry.path .. entry.note
      end, removable),
      "\n"
    )
  if vim.fn.confirm(prompt, "&Yes\n&No", 2) ~= 1 then
    return
  end

  for _, entry in ipairs(removable) do
    -- no --force: git refuses a tree that became dirty since the check
    local _, err = util.system({ "git", "worktree", "remove", entry.path }, { cwd = root })
    if err then
      vim.notify("Review Mode: " .. err, vim.log.levels.ERROR)
    else
      local number = vim.fs.basename(entry.path):match("^pr%-(%d+)$")
      if number then
        util.system({ "git", "update-ref", "-d", M.ref(number) }, { cwd = root })
        util.system({ "git", "update-ref", "-d", M.base_ref(number) }, { cwd = root })
      end
      hooks.emit("checkout_removed", { path = entry.path, pr = number })
    end
  end
end

return M
