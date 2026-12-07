-- fixture: gh
local harness = dofile(
  assert(os.getenv("REVIEW_MODE_PLUGIN_ROOT"), "REVIEW_MODE_PLUGIN_ROOT is required") .. "/scripts/lib/prelude.lua"
)

local function wait_for(predicate, message)
  assert(vim.wait(10000, predicate, 20), message)
end

local function git(args, cwd)
  local result = vim.system(vim.list_extend({ "git" }, args), { text = true, cwd = cwd }):wait()
  assert(result.code == 0, "git " .. table.concat(args, " ") .. ": " .. result.stderr)
  return vim.trim(result.stdout)
end

local function real(path)
  return vim.uv.fs_realpath(path) or path
end

local notifications = {}
vim.notify = function(msg, level)
  notifications[#notifications + 1] = { msg = tostring(msg), level = level }
end
local function notified(text, level)
  for _, n in ipairs(notifications) do
    if n.msg:find(text, 1, true) and (level == nil or n.level == level) then
      return true
    end
  end
  return false
end

local pr = require("review_mode")
local api = require("review_mode.api")
pr.setup({
  gitsigns = { enabled = false },
  nvim_tree = { enabled = false },
  comments = { enabled = false },
  viewed = { enabled = false },
  follow_head = false,
})

local events = {}
api.on("checkout_ready", function(ctx)
  events[#events + 1] = { name = "ready", ctx = ctx }
end)
api.on("checkout_removed", function(ctx)
  events[#events + 1] = { name = "removed", ctx = ctx }
end)

local user_repo = vim.uv.cwd()
local user_branch = git({ "rev-parse", "--abbrev-ref", "HEAD" })
local user_status = git({ "status", "--porcelain" })
local origin_tab = vim.api.nvim_get_current_tabpage()
-- the fixture repo's origin is "." so the PR ref it fetches lives here too
git({ "update-ref", "refs/pull/123/head", "feature" })
local feature_sha = git({ "rev-parse", "feature" })
local checkout = require("review_mode.checkout")
local tree = checkout.default_path(user_repo, "owner/repo", "123")
assert(
  vim.startswith(tree, vim.fs.joinpath(vim.fn.stdpath("cache"), "review-mode", "worktrees", "owner_repo-")),
  "tree is not under the cache, per repo: " .. tree
)

local function review(target)
  local done, ok, result
  api.review_pr({ pr = target }, function(success, value)
    done, ok, result = true, success, value
  end)
  wait_for(function()
    return done
  end, "review_pr did not finish")
  assert(ok, "review_pr failed: " .. vim.inspect(result))
  wait_for(function()
    return api.is_changed_file("file.txt")
  end, "checkout review did not load changed files")
  return result
end

-- 1. checkout: a detached worktree at the cache path, at the PR head
local first = review("https://github.com/owner/repo/pull/123")
assert(vim.uv.fs_stat(tree), "worktree was not created at " .. tree)
assert(real(first.path) == real(tree), "worktree path " .. first.path .. " is not the cache path")
assert(git({ "rev-parse", "HEAD" }, tree) == feature_sha, "worktree is not at the PR head")
assert(first.head == feature_sha, "result head is not the fetched PR head")
assert(events[1] and events[1].name == "ready" and events[1].ctx.pr == "123", "checkout_ready was not emitted")

-- the user's checkout, branch and cwd are untouched
assert(git({ "rev-parse", "--abbrev-ref", "HEAD" }, user_repo) == user_branch, "user branch changed")
assert(git({ "status", "--porcelain" }, user_repo) == user_status, "user working tree changed")
assert(real(vim.fn.getcwd(-1, -1)) == real(user_repo), "global cwd changed")
assert(
  real(vim.fn.getcwd(-1, vim.api.nvim_tabpage_get_number(origin_tab))) == real(user_repo),
  "origin tab cwd changed"
)

-- the session lives in its own tab, rooted in the worktree, with a tab-local cwd
local review_tab = vim.api.nvim_get_current_tabpage()
assert(review_tab ~= origin_tab, "checkout review did not open its own tabpage")
assert(vim.fn.haslocaldir(-1, 0) == 1, "review tab has no tab-local cwd")
assert(real(vim.fn.getcwd()) == real(tree), "review tab cwd is not the worktree")
assert(real(api.session().root) == real(tree), "session root is not the worktree")
assert(api.session().pr == "123" and api.session().repo == "owner/repo", "session context not passed in")
wait_for(function()
  return vim.startswith(real(vim.api.nvim_buf_get_name(0)), real(tree) .. "/")
end, "changed file did not open from under the worktree")

-- stepping out returns to the user's tab and keeps the review tab
pr.leave()
assert(vim.api.nvim_get_current_tabpage() == origin_tab, "leaving did not return to the origin tab")
pr.enter()
assert(vim.api.nvim_get_current_tabpage() == review_tab, "entering did not return to the review tab")

-- 2. a second call reuses the tree
local second = review("123")
assert(second.reused and not second.dirty, "second checkout did not reuse the clean tree")
assert(real(api.session().root) == real(tree), "reused session root moved")
local listed = git({ "worktree", "list", "--porcelain" }, user_repo)
local _, tree_count = listed:gsub("pr%-123", "")
assert(tree_count == 1, "second checkout created another worktree")
assert(#vim.api.nvim_list_tabpages() == 2, "restarting a checkout review leaked a tabpage")

-- 2b. a clean tree with a commit of its own (a trial suggestion committed on
-- its detached HEAD): the commit gets pinned to refs/review-mode/local/pr-123
-- so nothing can orphan it — and with the pin in place the tree is removable
git({ "commit", "-q", "--allow-empty", "-m", "my trial commit" }, tree)
local my_commit = git({ "rev-parse", "HEAD" }, tree)
notifications = {}
local committed = review("123")
assert(committed.dirty, "a tree with a local commit was not reported dirty")
assert(git({ "rev-parse", "HEAD" }, tree) == my_commit, "a tree with a local commit was moved to the PR head")
assert(notified("my trial commit", vim.log.levels.WARN), "reusing a tree with a local commit did not say why")
assert(
  git({ "rev-parse", "--verify", "--quiet", "refs/review-mode/local/pr-123" }, user_repo) == my_commit,
  "the local commit was not pinned"
)
pr.stop()
local pin_confirms = {}
vim.fn.confirm = function(prompt)
  pin_confirms[#pin_confirms + 1] = prompt
  return 1
end
pr.checkout_clean("123")
assert(#pin_confirms == 1, "CheckoutClean did not ask before removing the pinned-commit tree")
assert(not vim.uv.fs_stat(tree), "CheckoutClean did not remove the pinned-commit tree")
assert(
  git({ "rev-parse", "--verify", "--quiet", "refs/review-mode/local/pr-123" }, user_repo) == my_commit,
  "removing the tree orphaned the pinned commit"
)

-- 2c. a review tree renamed by hand (no pr-<n> in its name) with a commit of
-- its own is still refused: without a PR ref to exclude, its commit counts
local odd = vim.fs.joinpath(vim.fs.dirname(tree), "renamed-by-hand")
git({ "worktree", "add", "-q", "--detach", odd, feature_sha })
git({ "commit", "-q", "--allow-empty", "-m", "my odd commit" }, odd)
vim.fn.confirm = function()
  return 2
end
notifications = {}
pr.checkout_clean()
assert(vim.uv.fs_stat(odd), "CheckoutClean removed a renamed tree holding a local commit")
assert(notified("my odd commit", vim.log.levels.WARN), "CheckoutClean did not keep the renamed tree's commit")
git({ "worktree", "remove", "--force", odd })

-- 3. a dirty tree when the PR head moved gets asked what to do: keep as-is,
-- update keeping the work, or reset to the new head
local recreated = review("123")
assert(not recreated.dirty, "recreated tree is not clean")

-- the pull ref always moves forward — a new commit on the user's feature
-- branch — like a real PR update
local function move_pr_head()
  git({ "commit", "-q", "--allow-empty", "-m", "pr head moved" }, user_repo)
  local sha = git({ "rev-parse", "HEAD" }, user_repo)
  git({ "update-ref", "refs/pull/123/head", "HEAD" }, user_repo)
  return sha
end

vim.fn.writefile({ "my local edit" }, vim.fs.joinpath(tree, "file.txt"))
local moved_sha = move_pr_head()

local select_prompts = {}
local select_choice = "Review it as-is"
vim.ui.select = function(items, opts, callback)
  select_prompts[#select_prompts + 1] = opts and opts.prompt
  callback(select_choice)
end

-- 3a. keep as-is: nothing moves
local third = review("123")
assert(third.dirty, "dirty tree was not reported dirty")
assert(git({ "rev-parse", "HEAD" }, tree) == feature_sha, "as-is moved the tree to the new PR head")
assert(vim.fn.readfile(vim.fs.joinpath(tree, "file.txt"))[1] == "my local edit", "dirty edit was lost")
assert(
  select_prompts[#select_prompts] and select_prompts[#select_prompts]:find("uncommitted changes", 1, true),
  "the moved-head prompt did not describe the work"
)
pr.stop()

-- uncommitted work still refuses removal, without even asking
notifications = {}
local refused_confirms = 0
vim.fn.confirm = function()
  refused_confirms = refused_confirms + 1
  return 1
end
pr.checkout_clean()
assert(vim.uv.fs_stat(tree), "CheckoutClean removed a dirty tree")
assert(refused_confirms == 0, "CheckoutClean asked to remove a dirty tree")
assert(notified("uncommitted changes", vim.log.levels.WARN), "CheckoutClean did not say why it refused")

-- 3b. update keeping the work: stash → move to the new head → pop
select_choice = "Update to the new PR head, keep my work"
local updated = review("123")
assert(updated.reused, "update-keep did not reuse the tree")
assert(git({ "rev-parse", "HEAD" }, tree) == moved_sha, "update-keep did not move HEAD to the new head")
assert(
  vim.fn.readfile(vim.fs.joinpath(tree, "file.txt"))[1] == "my local edit",
  "update-keep lost the uncommitted edit"
)
assert(git({ "stash", "list" }, tree) == "", "update-keep left a stash behind")
pr.stop()

-- 3c. local commits are replayed onto the new head and stay pinned
git({ "commit", "-q", "-am", "wip on the pr tree" }, tree)
local newer_sha = move_pr_head()
review("123")
local wip_sha = git({ "rev-parse", "HEAD" }, tree)
assert(git({ "log", "-1", "--format=%s" }, tree) == "wip on the pr tree", "update-keep dropped the local commit")
assert(git({ "rev-parse", "HEAD^" }, tree) == newer_sha, "update-keep did not replay onto the new head")
assert(git({ "status", "--porcelain" }, tree) == "", "update-keep left the tree dirty")
assert(
  git({ "rev-parse", "--verify", "--quiet", "refs/review-mode/local/pr-123" }, user_repo) == wip_sha,
  "the replayed commit was not re-pinned"
)
pr.stop()

-- 3d. reset discards the tree's work — pinned commits survive it
local newest_sha = move_pr_head()
vim.fn.confirm = function()
  return 1
end
select_choice = "Reset to the new PR head (discard my work)"
review("123")
assert(git({ "rev-parse", "HEAD" }, tree) == newest_sha, "reset did not land on the new head")
assert(git({ "status", "--porcelain" }, tree) == "", "reset left the tree dirty")
assert(
  git({ "rev-parse", "--verify", "--quiet", "refs/review-mode/local/pr-123" }, user_repo) == wip_sha,
  "reset lost the pinned commits"
)
pr.stop()

-- 4. a clean tree is removed only after confirmation
local confirms = {}
git({ "checkout", "--", "file.txt" }, tree)
vim.fn.confirm = function(prompt)
  confirms[#confirms + 1] = prompt
  return 2
end
pr.checkout_clean("123")
assert(#confirms == 1 and vim.uv.fs_stat(tree), "declining the confirmation still removed the tree")
vim.fn.confirm = function(prompt)
  confirms[#confirms + 1] = prompt
  return 1
end
pr.checkout_clean("123")
assert(#confirms == 2, "CheckoutClean did not confirm")
assert(not vim.uv.fs_stat(tree), "CheckoutClean did not remove the clean tree")
assert(events[#events].name == "removed" and events[#events].ctx.pr == "123", "checkout_removed was not emitted")

-- 5. prepare_checkout overrides where the tree comes from
git({ "update-ref", "refs/pull/123/head", "feature" })
local alt = vim.fs.joinpath(vim.fn.tempname(), "my-tool-tree")
local seen
pr.config().hooks.prepare_checkout = function(ctx)
  seen = ctx
  git({ "worktree", "add", "--detach", alt, ctx.ref }, ctx.root)
  return alt
end
local hooked = review("123")
assert(hooked.path == alt, "prepare_checkout path was not used")
assert(real(api.session().root) == real(alt), "session is not rooted at the hook's path")
assert(not vim.uv.fs_stat(tree), "default worktree was created despite the hook")
assert(seen.pr == "123" and seen.repo == "owner/repo" and seen.base == "main", "hook ctx is missing PR context")
assert(
  seen.head == git({ "rev-parse", "refs/pull/123/head" }, user_repo) and seen.ref == "refs/review-mode/pr/123",
  "hook ctx is missing head/ref"
)
assert(real(seen.default_path) == real(tree) or seen.default_path == tree, "hook ctx default_path is wrong")
assert(real(seen.root) == real(user_repo), "hook ctx root is wrong")
pr.stop()
pr.config().hooks.prepare_checkout = nil
git({ "worktree", "remove", alt }, user_repo)
harness.done()
