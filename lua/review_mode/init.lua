local M = {}
local providers = require("review_mode.providers")

local comments_ui = require("review_mode.comments")
local core = require("review_mode.state")
local util = require("review_mode.util")
local diff = require("review_mode.diff")
local hooks = require("review_mode.hooks")
local api = require("review_mode.api")
local picker = require("review_mode.picker")
local panel = require("review_mode.panel")

-- panel entry points stay on the module root so keymaps and commands keep working
M.list_viewed = picker.list_viewed
M.grep = picker.grep
M.actions = function()
  return picker.actions(M.action_items())
end
M.open_panel = panel.open_panel
M.close_panel = panel.close_panel
M.toggle_panel = panel.toggle_panel
M.panel_is_open = panel.panel_is_open
M.panel_win = panel.panel_win
M.show_thread = panel.show_thread
M.reply = panel.reply
M.compose_comment = panel.compose_comment
M.apply_suggestion = panel.apply_suggestion
M.composer_submit = panel.composer_submit
M.composer_cancel = panel.composer_cancel
M.composer_reference = panel.composer_reference
M.composer_suggest = panel.composer_suggest
local viewed_state = require("review_mode.viewed")
local github = require("review_mode.github")
local checkout = require("review_mode.checkout")
local moved = require("review_mode.moved")
local git = require("review_mode.git")

M.flush_viewed_sync = viewed_state.flush_viewed_sync

local state = core.state
local trim = util.trim
local system_async = util.system_async
local gh_json_async = util.gh_json_async
local ensure_active = util.ensure_active
local current_relpath = util.current_relpath
local buf_relpath = util.buf_relpath

local ns = vim.api.nvim_create_namespace("review_mode_normal")

local setup_done = false

local function active_pr_arg()
  if state.pr and state.pr ~= "" then
    return tostring(state.pr)
  end
  return util.env_value("GH_REVIEW_PR")
end

local function pr_url_async(callback)
  if state.external_provider then
    return state.external_provider.url(providers.context(), callback)
  end
  if state.provider == "gitlab" then
    local url = require("review_mode.providers.gitlab").web_url()
    callback(url, not url and "merge request metadata is still loading" or nil)
    return
  end
  if state.provider == "local" then
    callback(nil, "a local review has no PR to open")
    return
  end
  local args = { "pr", "view" }
  local pr = active_pr_arg()
  if pr then
    args[#args + 1] = pr
  end
  vim.list_extend(args, { "--json", "url", "-q", ".url" })
  system_async(vim.list_extend({ "gh" }, args), { env = util.gh_env() }, callback)
end

local function repo_slug_async(generation, callback)
  local repo = state.repo or util.env_value("GH_REVIEW_REPO")
  if repo then
    callback(repo, nil)
    return
  end

  system_async(
    { "gh", "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner" },
    { env = util.gh_env() },
    function(slug, err)
      if not core.is_current(generation) then
        return
      end
      callback(slug, err)
    end
  )
end

local function pr_view_args()
  local args = {
    "pr",
    "view",
  }

  local pr = active_pr_arg()
  if pr then
    args[#args + 1] = pr
  end

  vim.list_extend(args, {
    "--json",
    "baseRefName,headRefOid,number,changedFiles",
  })
  return args
end

local function pr_meta_async(generation, callback)
  if state.external_provider then
    return state.external_provider.metadata(providers.context(), function(value, err)
      callback(value and value.meta, err)
    end)
  end
  if state.provider == "gitlab" then
    return require("review_mode.providers.gitlab").mr_meta_async(generation, callback)
  end
  gh_json_async(pr_view_args(), function(meta, err)
    if not core.is_current(generation) then
      return
    end
    callback(meta, err)
  end)
end

-- The PR file the cursor is on, for navigation and viewed marks. The base pane
-- (pr-base://) and the unified diff (pr-diff://) are views of a changed file
-- with no path of their own, so they answer for the file they show; without
-- that ]f and <leader>rv there act as if no file were open. Their lines are not
-- the file's, so anything anchored to a line keeps current_relpath().
local function review_relpath()
  local bufnr = vim.api.nvim_get_current_buf()
  if state.old_buf and bufnr == state.old_buf and state.old_path then
    return state.old_path
  end
  return current_relpath()
end

local nav_window

local function current_file_index(path)
  path = path or review_relpath()
  if not path then
    return nil
  end
  return state.file_index[path]
end

local function jump_to_path(path, line)
  if not path then
    return false
  end

  if state.old_layout == "side_by_side" then
    local target_win = state.old_target_win
    if target_win and vim.api.nvim_win_is_valid(target_win) then
      vim.api.nvim_set_current_win(target_win)
    end
    diff.close_old_view()
  elseif state.old_layout == "unified" and vim.api.nvim_get_current_win() == state.old_target_win then
    -- the jump replaces the diff in its window: close it first, so its fold
    -- options go with it
    diff.close_old_view()
  else
    -- the jump lands in the review's file window: a special window under the
    -- cursor (tree, panel, terminal) never gets an :edit, and a window the
    -- user opened on purpose keeps its buffer
    local nav = nav_window()
    if nav and vim.api.nvim_get_current_win() ~= nav then
      vim.api.nvim_set_current_win(nav)
    end
  end

  local full_path = vim.fs.joinpath(state.root, path)
  -- silent: the '"path" N lines' echo wraps past cmdheight=1 into a hit-enter
  -- prompt on every jump
  if vim.uv.fs_stat(full_path) then
    vim.cmd("silent edit " .. vim.fn.fnameescape(full_path))
  else
    vim.cmd("silent edit " .. vim.fn.fnameescape(path))
  end

  vim.api.nvim_win_set_cursor(0, { util.clamp_line(line), 0 })
  vim.cmd("normal! zz")
  state.nav_win = vim.api.nvim_get_current_win()
  return true
end

local function comment_line(comment)
  return tonumber(comment.line) or tonumber(comment.original_line) or tonumber(comment.start_line)
end

local function comment_positions(unresolved_only)
  local positions = {}
  for _, path in ipairs(state.file_order) do
    for _, comment in ipairs(state.comments[path] or {}) do
      local line = comment_line(comment)
      -- a base-side (LEFT) comment's line numbers the old file, not this one
      if line and comment.side ~= "LEFT" and not (unresolved_only and comment.is_resolved) then
        positions[#positions + 1] = {
          path = path,
          line = line,
        }
      end
    end
  end

  table.sort(positions, function(left, right)
    local left_index = state.file_index[left.path] or math.huge
    local right_index = state.file_index[right.path] or math.huge
    if left_index == right_index then
      return left.line < right.line
    end
    return left_index < right_index
  end)

  return positions
end

local function clear_buffer_marks(bufnr)
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
  end
end

local function annotate_buffer(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  -- stepped out with mode.signs_when_out = false: leave() cleared the signs,
  -- and a buffer entered or refreshed since must not draw them back
  if state.active and not state.in_mode and not state.config.mode.signs_when_out then
    clear_buffer_marks(bufnr)
    return
  end
  clear_buffer_marks(bufnr)
  moved.annotate(bufnr)

  if not state.active or not state.root then
    return
  end

  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return
  end

  local path = vim.fs.relpath(state.root, name)
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  for index, line in ipairs(path and state.hunks[path] or {}) do
    if line <= line_count and viewed_state.is_hunk_viewed(path, (state.hunk_hashes[path] or {})[index]) then
      -- below the comment signs (160), so a thread on the same line wins
      vim.api.nvim_buf_set_extmark(bufnr, ns, line - 1, 0, {
        sign_text = "✓",
        sign_hl_group = "NonText",
        priority = 90,
      })
    end
  end

  local comments = path and require("review_mode.review").with_pending(state.comments[path], path) or nil
  if not comments then
    return
  end

  api.ensure_highlights()

  local grouped = {}
  for _, thread in ipairs(comments_ui.threads(comments, path)) do
    local line = thread.line
    -- A thread past the end of the buffer (the file shrank, or the line is an
    -- older commit's) has no row to sign, and a base-side (LEFT) thread numbers
    -- the old file: a sign on that number here would point at unrelated code.
    if line and line >= 1 and line <= line_count and thread.side ~= "LEFT" then
      grouped[line] = grouped[line] or {}
      table.insert(grouped[line], thread)
    end
  end

  local default_sign_hl = state.config.comments.sign_hl_group or "DiagnosticInfo"
  for line, line_threads in pairs(grouped) do
    local thread = line_threads[#line_threads]
    local sign_hl = default_sign_hl
    -- a draft starts its thread, but a sending reply ends one
    local unsent = false
    for _, comment in ipairs(thread.comments) do
      unsent = unsent or comment.is_pending or comment.is_sending
    end
    if thread.is_resolved then
      sign_hl = "ReviewModeResolved"
    elseif thread.is_outdated then
      sign_hl = "ReviewModeOutdated"
    elseif unsent then
      sign_hl = "ReviewModePending"
    end

    local virt_text
    if state.config.comments.virtual_text then
      local summary, badges = comments_ui.virtual_text(thread, { max_width = 72 })
      virt_text = {
        { "\t", "NonText" },
        { "■", sign_hl },
        { " " .. summary, "DiagnosticVirtualTextInfo" },
      }
      if badges then
        virt_text[#virt_text + 1] = { badges, "ReviewModeReaction" }
      end
    end

    vim.api.nvim_buf_set_extmark(bufnr, ns, line - 1, 0, {
      sign_text = api.comment_sign(),
      sign_hl_group = sign_hl,
      virt_text = virt_text,
      virt_text_pos = "eol",
      priority = 160,
    })
  end
end

local function annotate_open_buffers()
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) then
      annotate_buffer(bufnr)
    end
  end
end

-- Resolve feedback -------------------------------------------------------------
-- Resolving a thread otherwise just makes it disappear: the sign is gone on the
-- next reload and nothing says why. Flash the line the thread sat on, in the
-- colour of its new state, so the action is confirmed where it happened. Its own
-- namespace on purpose -- the reload that follows clears `ns`, and this mark has
-- to outlive it without touching the real signs or virtual text.
local flash_ns = vim.api.nvim_create_namespace("review_mode_resolve_flash")
local flash_generation = 0

local function clear_resolve_flash()
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      vim.api.nvim_buf_clear_namespace(bufnr, flash_ns, 0, -1)
    end
  end
end

--- The path and line a thread sits on, searched across the changed files.
local function thread_location(thread_id)
  for _, path in ipairs(state.file_order or {}) do
    for _, thread in ipairs(comments_ui.threads(state.comments[path], path)) do
      if thread.id == thread_id then
        return path, thread.line
      end
    end
  end
  return nil, nil
end

--- Mark a thread's line as just resolved or just unresolved, briefly.
--- comments.resolve_flash_ms = 0 turns it off.
local function flash_thread_resolved(thread_id, resolved)
  local ms = (state.config.comments or {}).resolve_flash_ms
  if type(ms) ~= "number" or ms <= 0 or not state.active or not state.root then
    return
  end

  local path, line = thread_location(thread_id)
  if not path or not line then
    return
  end

  api.ensure_highlights()
  local hl = resolved and "ReviewModeResolved" or "ReviewModeUnresolved"
  local label = resolved and "resolved" or "unresolved"

  clear_resolve_flash()
  local marked = false
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) then
      local name = vim.api.nvim_buf_get_name(bufnr)
      if name ~= "" and vim.fs.relpath(state.root, name) == path then
        -- line-1 can be past the end of a buffer showing an older revision
        if line <= vim.api.nvim_buf_line_count(bufnr) then
          pcall(vim.api.nvim_buf_set_extmark, bufnr, flash_ns, line - 1, 0, {
            line_hl_group = hl,
            virt_text = { { "  " .. label, hl } },
            virt_text_pos = "eol",
            -- above the annotation layer (160) so the confirmation reads first
            priority = 200,
          })
          marked = true
        end
      end
    end
  end

  if not marked then
    return
  end

  flash_generation = flash_generation + 1
  local generation = flash_generation
  vim.defer_fn(function()
    -- a newer flash owns the marks now; let its own timer clear them
    if generation == flash_generation then
      clear_resolve_flash()
    end
  end, ms)
end
-- End resolve feedback ---------------------------------------------------------

local function refresh_tree()
  if not state.config.nvim_tree.enabled then
    return
  end

  pcall(function()
    require("nvim-tree.api").tree.reload()
  end)
end

local function refresh_comments_ui()
  annotate_open_buffers()
  refresh_tree()
  panel.schedule_refresh()
end

local function schedule_comments_ui_refresh()
  if state.ui_refresh_pending then
    return
  end

  state.ui_refresh_pending = true
  vim.defer_fn(function()
    state.ui_refresh_pending = false
    refresh_comments_ui()
  end, state.config.performance.ui_refresh_debounce_ms)
end

-- The feature modules announce changes instead of reaching into the UI, so the
-- redraw is wired up here, once. Registered after the function it calls, or the
-- closure would capture a global instead of the local.
hooks.on("viewed_changed", function()
  schedule_comments_ui_refresh()
end)

hooks.on("comments_loaded", function()
  schedule_comments_ui_refresh()
end)

hooks.on("pending_changed", function()
  schedule_comments_ui_refresh()
end)

hooks.on("conversation_loaded", function()
  panel.schedule_refresh()
end)

-- Resolve feedback: the flash rides the event, not the network call, so the
-- GitLab provider's own resolve and any future one get it for free.
hooks.on("thread_resolved", function(data)
  flash_thread_resolved(data.thread_id, data.resolved)
end)
-- End resolve feedback

local function parse_changed_files(output)
  state.files = {}
  state.renames = {}
  state.file_stats = {}
  state.file_order = {}
  state.file_index = {}
  state.dirs = {}
  state.hunks = {}
  state.hunks_loaded = {}
  state.hunks_loading = {}
  state.hunk_hashes = {}
  state.hunk_ranges = {}
  state.hunk_callbacks = {}

  for _, entry in ipairs(git.parse_z(output)) do
    local path, status = entry.path, entry.status
    state.files[path] = status
    state.renames[path] = entry.old_path
    if not status:match("^D") then
      state.file_order[#state.file_order + 1] = path
      state.file_index[path] = #state.file_order
    end

    local dir = vim.fs.dirname(path)
    while dir and dir ~= "." and dir ~= "" do
      state.dirs[dir] = true
      dir = vim.fs.dirname(dir)
    end
  end
  state.files_loaded = true
end

local function parse_numstat_count(value)
  if value == "-" then
    return nil
  end
  return tonumber(value) or 0
end

local function parse_changed_file_stats(output)
  state.file_stats = {}
  for _, entry in ipairs(git.parse_z(output, true)) do
    state.file_stats[entry.path] = {
      additions = parse_numstat_count(entry.additions),
      deletions = parse_numstat_count(entry.deletions),
      -- numstat prints "-" for files it cannot diff
      binary = entry.additions == "-",
    }
  end
end

-- Returns start lines by path, a content key per hunk (viewed.hunk_keys) by
-- path, and each hunk's { first, last } new-side lines by path (last < first
-- for a pure deletion, which changes no new line).
local function parse_hunks_by_path(patch)
  local by_path, keys, ranges = {}, {}, {}
  for _, file in ipairs(git.parse_patch(patch)) do
    local path = file.new_path
    if path then
      by_path[path], ranges[path] = {}, {}
      local bodies = {}
      for _, hunk in ipairs(file.hunks) do
        by_path[path][#by_path[path] + 1] = math.max(1, hunk.new_start)
        table.insert(ranges[path], { hunk.new_start, hunk.new_start + hunk.new_count - 1 })
        local body = {}
        for _, line in ipairs(hunk.lines) do
          if line:match("^[-+]") then
            body[#body + 1] = line
          end
        end
        bodies[#bodies + 1] = body
      end
      keys[path] = viewed_state.hunk_keys(bodies)
    end
  end
  return by_path, keys, ranges
end

-- forward: the merge base resolves inside the map build, and a gitsigns base
-- already applied has to follow it
local set_gitsigns_base

-- The merge base with the base branch, once per load: the base side of the
-- review is read from it (core.base_rev). A local review's base already is one.
-- Resolved alongside the maps, not before them, so it costs the load no time.
local function resolve_merge_base(generation)
  if state.head_ref ~= nil then
    state.merge_base = nil
    return
  end
  system_async({ "git", "merge-base", core.base_ref(), "HEAD" }, { cwd = state.root }, function(sha)
    if not core.is_current(generation) then
      return
    end
    sha = sha ~= "" and sha or nil
    local changed = sha ~= state.merge_base
    state.merge_base = sha
    if changed and state.gitsigns_base_applied then
      set_gitsigns_base()
    end
  end)
end

local function build_changed_maps_async(generation, callback)
  core.reset_changed_data()
  state.maps_loading = true
  local token = core.maps_token()
  resolve_merge_base(generation)
  system_async(git.diff({ "--name-status", "-z", "--find-renames", core.diff_range() }), {
    cwd = state.root,
    raw = true,
  }, function(output, err)
    if not core.maps_current(token) then
      return
    end

    state.maps_loading = false
    if not output then
      state.maps_loaded = true
      callback(err or "failed to load changed files")
      return
    end

    parse_changed_files(output)
    -- every consumer (]f, ]r across files, pickers, api.files) walks file_order,
    -- so it is reordered once, before maps_loaded lets any of them in. The
    -- reading order reads the changed files, so it runs on the next tick, while
    -- numstat is in flight, rather than inside this callback ahead of it; queued
    -- before numstat is even spawned, so it always lands before its callback.
    vim.schedule(function()
      if core.maps_current(token) then
        require("review_mode.order").apply(state)
      end
    end)
    system_async(
      git.diff({ "--numstat", "-z", "--find-renames", core.diff_range() }),
      { cwd = state.root, raw = true },
      function(numstat)
        if not core.maps_current(token) then
          return
        end

        if numstat then
          parse_changed_file_stats(numstat)
        end
        state.maps_loaded = true
        callback(nil)
      end
    )
  end)
end

local function finish_hunks_for_path(path, hunks, keys, ranges)
  state.hunks[path] = hunks or {}
  state.hunk_hashes[path] = keys or {}
  state.hunk_ranges[path] = ranges or {}
  if state.hunk_viewed[path] then
    -- the viewed-hunk signs can only be drawn once the keys are known
    schedule_comments_ui_refresh()
  end
  state.hunks_loaded[path] = true
  state.hunks_loading[path] = false
  state.prefetch_seen[path] = nil

  local callbacks = state.hunk_callbacks[path] or {}
  state.hunk_callbacks[path] = nil
  for _, queued_callback in ipairs(callbacks) do
    queued_callback(state.hunks[path])
  end
end

local function gitsigns_hunk_lines(bufnr)
  -- gitsigns' hunks include whitespace-only ones
  if not state.config.gitsigns.enabled or not package.loaded["gitsigns"] or state.config.diff.ignore_whitespace then
    return nil
  end

  bufnr = bufnr or 0
  if bufnr ~= 0 and not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end

  if vim.bo[bufnr].modified then
    return nil
  end

  local ok, gitsigns = pcall(require, "gitsigns")
  if not ok or type(gitsigns.get_hunks) ~= "function" then
    return nil
  end

  local hunks_ok, hunks = pcall(gitsigns.get_hunks, bufnr)
  if not hunks_ok or type(hunks) ~= "table" then
    return nil
  end

  local found = {}
  for _, hunk in ipairs(hunks) do
    local added = type(hunk) == "table" and hunk.added or nil
    local line = type(added) == "table" and tonumber(added.start) or nil
    if line then
      -- gitsigns' hunk.lines are the same +/- lines git prints, so the keys match
      found[#found + 1] = {
        line = math.max(1, line),
        body = type(hunk.lines) == "table" and hunk.lines or {},
        range = { line, line + (tonumber(added.count) or 1) - 1 },
      }
    end
  end

  if #found == 0 then
    return nil
  end

  table.sort(found, function(left, right)
    return left.line < right.line
  end)
  local lines, bodies, ranges = {}, {}, {}
  for index, item in ipairs(found) do
    lines[index] = item.line
    bodies[index] = item.body
    ranges[index] = item.range
  end
  return lines, viewed_state.hunk_keys(bodies), ranges
end

local function should_delay_for_gitsigns(bufnr)
  bufnr = bufnr or 0
  if bufnr ~= 0 and not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end

  return state.config.gitsigns.enabled and package.loaded["gitsigns"] and not vim.bo[bufnr].modified
end

local function finish_hunks_from_gitsigns(path, bufnr)
  if not path or state.hunks_loaded[path] then
    return state.hunks_loaded[path] == true
  end

  if buf_relpath(bufnr or 0) ~= path then
    return false
  end

  local lines, keys, ranges = gitsigns_hunk_lines(bufnr)
  if not lines then
    return false
  end

  finish_hunks_for_path(path, lines, keys, ranges)
  return true
end

local function load_hunks_for_paths(paths, on_done)
  local pending_paths = {}
  local needs_rename_detection = false
  for _, path in ipairs(paths) do
    if path and state.files[path] and not state.hunks_loaded[path] and not state.hunks_loading[path] then
      state.hunks_loading[path] = true
      pending_paths[#pending_paths + 1] = path
      if tostring(state.files[path]):match("^R") then
        needs_rename_detection = true
      end
    end
  end

  if #pending_paths == 0 then
    if on_done then
      on_done()
    end
    return
  end

  local token = core.maps_token()
  local args = { "--unified=0", "--diff-filter=ACMRT" }
  args[#args + 1] = needs_rename_detection and "--find-renames" or "--no-renames"
  if state.config.diff.ignore_whitespace then
    args[#args + 1] = "-w"
  end
  vim.list_extend(args, { core.diff_range(), "--" })
  -- a renamed file's old path too: pathspec limits before rename detection
  args = git.diff(vim.list_extend(args, git.pathspec(pending_paths, state.renames)))

  system_async(args, { cwd = state.root }, function(patch)
    if not core.maps_current(token) then
      return
    end

    local by_path, keys, ranges = parse_hunks_by_path(patch or "")
    for _, path in ipairs(pending_paths) do
      finish_hunks_for_path(path, by_path[path] or {}, keys[path], ranges[path])
    end

    if on_done then
      on_done()
    end
  end)
end

local function load_hunks_for_path(path, callback)
  if state.hunks_loaded[path] then
    callback(state.hunks[path] or {})
    return
  end

  if finish_hunks_from_gitsigns(path, 0) then
    callback(state.hunks[path] or {})
    return
  end

  state.hunk_callbacks[path] = state.hunk_callbacks[path] or {}
  state.hunk_callbacks[path][#state.hunk_callbacks[path] + 1] = callback
  if state.hunks_loading[path] then
    return
  end

  load_hunks_for_paths({ path })
end

local function maybe_with_hunks(path, callback)
  if not path then
    return
  end

  load_hunks_for_path(path, callback)
end

local function pump_hunk_prefetch()
  local config = state.config.performance.hunk_prefetch
  if not config.enabled then
    return
  end

  while state.prefetch_active < config.concurrency and #state.prefetch_queue > 0 do
    local batch = {}
    while #batch < config.count and #state.prefetch_queue > 0 do
      local path = table.remove(state.prefetch_queue, 1)
      if path and state.files[path] and not state.hunks_loaded[path] and not state.hunks_loading[path] then
        batch[#batch + 1] = path
      end
    end

    if #batch == 0 then
      return
    end

    state.prefetch_active = state.prefetch_active + 1
    load_hunks_for_paths(batch, function()
      state.prefetch_active = math.max(0, state.prefetch_active - 1)
      pump_hunk_prefetch()
    end)
  end
end

local function enqueue_hunk_prefetch(paths)
  local config = state.config.performance.hunk_prefetch
  if not config.enabled or not state.maps_loaded then
    return
  end

  for _, path in ipairs(paths or {}) do
    if
      path
      and state.files[path]
      and not state.hunks_loaded[path]
      and not state.hunks_loading[path]
      and not state.prefetch_seen[path]
    then
      state.prefetch_seen[path] = true
      state.prefetch_queue[#state.prefetch_queue + 1] = path
    end
  end

  pump_hunk_prefetch()
end

local function nearby_paths(path)
  local results = {}
  local count = state.config.performance.hunk_prefetch.count
  local index = path and state.file_index[path] or 1

  for offset = 0, count - 1 do
    local next_path = state.file_order[index + offset]
    if next_path then
      results[#results + 1] = next_path
    end
  end

  if path and state.file_index[path] then
    for offset = 1, math.floor(count / 2) do
      local prev_path = state.file_order[state.file_index[path] - offset]
      if prev_path then
        results[#results + 1] = prev_path
      end
    end
  end

  return results
end

local function prefetch_near_path(path)
  enqueue_hunk_prefetch(nearby_paths(path))
end

local function prefetch_focused_path(path, bufnr)
  if
    not state.config.performance.hunk_prefetch.enabled
    or not state.maps_loaded
    or not path
    or not state.files[path]
  then
    return
  end

  if finish_hunks_from_gitsigns(path, bufnr or 0) then
    prefetch_near_path(path)
    return
  end

  if should_delay_for_gitsigns(bufnr or 0) then
    local token = core.maps_token()
    local delay = tonumber(state.config.performance.hunk_prefetch.gitsigns_delay_ms or 0) or 0
    vim.defer_fn(function()
      if not core.maps_current(token) then
        return
      end

      if finish_hunks_from_gitsigns(path, bufnr or 0) then
        prefetch_near_path(path)
        return
      end

      if not state.hunks_loaded[path] and not state.hunks_loading[path] then
        load_hunks_for_paths({ path }, function()
          prefetch_near_path(path)
        end)
      end
    end, delay)
    return
  end

  if state.hunks_loaded[path] then
    prefetch_near_path(path)
    return
  end

  if state.hunks_loading[path] then
    return
  end

  load_hunks_for_paths({ path }, function()
    prefetch_near_path(path)
  end)
end

local function prefetch_current_buffer(bufnr)
  if not state.active or not state.maps_loaded then
    return
  end

  local path = buf_relpath(bufnr or 0)
  if path and state.files[path] then
    prefetch_focused_path(path, bufnr or 0)
  end
end

local function start_background_hunk_scan()
  local config = state.config.performance.background_hunk_scan
  if
    not config.enabled
    or state.background_hunk_scan_loading
    or #state.file_order == 0
    or #state.file_order > config.max_files
  then
    return
  end

  state.background_hunk_scan_loading = true
  local token = core.maps_token()
  -- a scan the maps outlived must not clear the flag of the scan that replaced it
  local function stale()
    if core.maps_current(token) then
      return false
    end
    if state.maps_generation == token.maps then
      state.background_hunk_scan_loading = false
    end
    return true
  end
  vim.defer_fn(function()
    if stale() then
      return
    end
    if not state.maps_loaded then
      state.background_hunk_scan_loading = false
      return
    end

    local args = git.diff({ "--unified=0", "--find-renames", "--diff-filter=ACMRT", core.diff_range() })
    if state.config.diff.ignore_whitespace then
      table.insert(args, #args, "-w")
    end
    system_async(args, { cwd = state.root }, function(patch)
      if stale() then
        return
      end

      local by_path, keys, ranges = parse_hunks_by_path(patch or "")
      for _, path in ipairs(state.file_order) do
        if not state.hunks_loaded[path] then
          finish_hunks_for_path(path, by_path[path] or {}, keys[path], ranges[path])
        end
      end
      state.background_hunk_scan_loading = false
    end)
  end, config.delay_ms)
end

local function first_hunk_line(path)
  local hunks = state.hunks[path] or {}
  for _, line in ipairs(hunks) do
    if not moved.skip_hunk(path, line) then
      return line
    end
  end
  return hunks[1] or 1
end

-- the reflog is appended on every commit, amend, rebase and checkout, so its
-- size+mtime is a cheap stand-in for "HEAD moved" with no subprocess per event
local head_watch = {}

function head_watch.stamp()
  if not state.head_log_path then
    return nil
  end

  local stat = vim.uv.fs_stat(state.head_log_path)
  if not stat then
    return nil
  end

  local mtime = stat.mtime or {}
  return string.format("%d:%d:%d", stat.size or 0, mtime.sec or 0, mtime.nsec or 0)
end

-- ponytail: the baseline is stamped when rev-parse returns, not when the changed
-- maps were built, so a commit landing in that window is baked into the baseline
-- and not followed until HEAD next moves. Closing it without blocking start
-- means also returning HEAD's sha here and reloading if it differs from the sha
-- the maps were built from; not worth it unless someone actually hits it.
function head_watch.start(generation)
  state.head_log_path = nil
  state.head_log_stamp = nil
  system_async({ "git", "rev-parse", "--git-path", "logs/HEAD" }, { cwd = state.root }, function(path)
    if not core.is_current(generation) or not path or path == "" then
      return
    end

    if not vim.startswith(path, "/") then
      path = vim.fs.joinpath(state.root, path)
    end
    state.head_log_path = path
    state.head_log_stamp = head_watch.stamp()
  end)
end

function head_watch.reload()
  local generation = state.generation
  build_changed_maps_async(generation, function(err)
    if not core.is_current(generation) then
      return
    end

    if err then
      vim.notify("Review Mode: " .. tostring(err), vim.log.levels.WARN)
      return
    end

    annotate_open_buffers()
    refresh_tree()
    prefetch_current_buffer()
    start_background_hunk_scan()
    moved.load()
    vim.notify(string.format("Review Mode: HEAD moved, %d changed files", #state.file_order))
  end)

  -- new comments must anchor to a commit GitHub knows about, not the SHA we
  -- captured when the review started. A local review has no forge to ask.
  if state.provider == "local" then
    return
  end
  pr_meta_async(generation, function(meta)
    if not core.is_current(generation) or not meta then
      return
    end
    state.head = meta.headRefOid or state.head
  end)
end

-- where HEAD was and is, from the reflog lines appended since the `previous`
-- stamp: the first one's old sha and the last one's new sha
function head_watch.moved(previous)
  local size = tonumber(tostring(previous):match("^(%d+):"))
  local file = size and io.open(state.head_log_path, "r")
  if not file then
    return nil
  end
  file:seek("set", size)
  local from, to
  for line in file:lines() do
    local old, new = line:match("^(%x+) (%x+) ")
    from, to = from or old, new or to
  end
  file:close()
  return from, to
end

function head_watch.check()
  if not state.config.follow_head or not state.active or not state.head_log_path or state.maps_loading then
    return
  end

  local stamp = head_watch.stamp()
  if not stamp or stamp == state.head_log_stamp then
    return
  end

  local from, to = head_watch.moved(state.head_log_stamp)
  state.head_log_stamp = stamp
  head_watch.reload()
  if from and to and from ~= to then
    hooks.emit("head_moved", { from = from, to = to })
  end
end

local function open_initial_change()
  if current_file_index() then
    return
  end

  local first_path
  for _, path in ipairs(state.file_order) do
    if not (state.file_stats[path] or {}).binary then
      first_path = path
      break
    end
  end
  if first_path then
    jump_to_path(first_path, first_hunk_line(first_path))
    maybe_with_hunks(first_path, function(hunks)
      if current_relpath() == first_path then
        jump_to_path(first_path, hunks[1] or 1)
      end
    end)
  end
end

-- event is the bare name ("start", "enter"); hooks.emit turns it into the
-- ReviewModeStart / ReviewModeEnter autocommand pattern callers already use.
local function announce(event)
  vim.g.review_mode = state.in_mode and "mode" or (state.active and "session" or nil)
  hooks.emit(event, {
    repo = state.repo,
    pr = state.pr,
    base = state.base,
    root = state.root,
    in_mode = state.in_mode,
    active = state.active,
  })
  util.redraw_status()
end

local function mode_action(action)
  if type(action) == "function" then
    return action
  end
  return function()
    local fn = M[action]
    if type(fn) == "function" then
      fn()
    end
  end
end

-- The user's global mapping of lhs, to hand back when a layer comes off.
-- maparg() answers the current buffer's own mapping when there is one (gitsigns
-- maps ]c per buffer), and mapset() of that on the way out would put it into
-- whatever buffer is current while the real global mapping was lost. A layer
-- only ever replaces the global mapping, so that is the one to keep.
local function global_mapping(lhs, mode)
  local found = vim.fn.maparg(lhs, mode, false, true)
  if vim.tbl_isempty(found) or found.buffer == 0 then
    return found
  end
  for _, map in ipairs(vim.api.nvim_get_keymap(mode)) do
    if map.lhsraw == found.lhsraw then
      return map
    end
  end
  return {}
end

local function apply_mode_keys()
  state.saved_keys = {}
  for lhs, action in pairs(state.config.mode.keys or {}) do
    if action == false then
      goto continue
    end
    -- keep whatever the user had, so leaving the mode is invisible to them
    state.saved_keys[lhs] = global_mapping(lhs, "n")
    vim.keymap.set("n", lhs, mode_action(action), {
      desc = "review-mode " .. lhs,
      silent = true,
    })
    ::continue::
  end
end

-- Readable names for which-key and :map, keyed by action
local session_key_desc = {
  toggle_panel = "Review: open the thread on this line (or toggle the panel)",
  comment_or_reply = "Review: comment (replies to a thread on the line)",
  comment = "Review: new thread on line/range",
  reply = "Review: reply to thread",
  toggle_resolve = "Review: resolve/unresolve thread",
  list_viewed = "Review: changed files",
  grep = "Review: grep the changed files",
  tree_filter = "Review: narrow the file tree to changed files",
  toggle_viewed = "Review: toggle file viewed",
  toggle_hunk_viewed = "Review: toggle hunk viewed",
  old_toggle = "Review: base diff",
  toggle_diff_layout = "Review: diff layout",
  toggle_diff_full_file = "Review: full-file diff",
  actions = "Review: actions",
  open_pending = "Review: pending review",
  stop = "Review: stop",
}

local function session_key_spec(value)
  if type(value) == "table" and value[1] ~= nil then
    return value[1], value.mode or "n"
  end
  return value, "n"
end

local function apply_session_keys()
  state.saved_session_keys = {}
  for lhs, value in pairs(state.config.session.keys or {}) do
    if value == false then
      goto continue
    end
    local action, modes = session_key_spec(value)
    modes = type(modes) == "table" and modes or { modes }
    for _, mode in ipairs(modes) do
      -- keep whatever the user had, so ending the review hands it back
      table.insert(state.saved_session_keys, { mode = mode, lhs = lhs, saved = global_mapping(lhs, mode) })
    end
    vim.keymap.set(modes, lhs, mode_action(action), {
      desc = type(action) == "string" and session_key_desc[action] or ("review-mode " .. lhs),
      silent = true,
    })
    ::continue::
  end
end

local function clear_session_keys()
  for _, entry in ipairs(state.saved_session_keys or {}) do
    pcall(vim.keymap.del, entry.mode, entry.lhs)
    if entry.saved and not vim.tbl_isempty(entry.saved) then
      pcall(vim.fn.mapset, entry.saved)
    end
  end
  state.saved_session_keys = {}
end

local function clear_mode_keys()
  for lhs, saved in pairs(state.saved_keys or {}) do
    pcall(vim.keymap.del, "n", lhs)
    if saved and not vim.tbl_isempty(saved) then
      pcall(vim.fn.mapset, saved)
    end
  end
  state.saved_keys = {}
end

-- a session started with opts.workspace (a checkout review) overrides the config
local function workspace_kind()
  return state.workspace or state.config.mode.workspace
end

local teardown

-- A window is review file area when it holds an ordinary file buffer. The
-- tree, the comment panel, terminals, and diff scratch windows are not, so a
-- jump never lands an :edit inside one of them.
local function real_file_win(win)
  return win ~= nil
    and vim.api.nvim_win_is_valid(win)
    and win ~= panel.panel_win()
    and vim.bo[vim.api.nvim_win_get_buf(win)].buftype == ""
end

-- The review's file window, where ]f/[f and thread jumps land. It is only
-- ever a window in the workspace tab (any tab in inplace mode), so a jump
-- from another tabpage returns to the review instead of editing there.
function nav_window()
  local tab = workspace_kind() == "tab" and state.workspace_tab or vim.api.nvim_get_current_tabpage()
  if not tab or not vim.api.nvim_tabpage_is_valid(tab) then
    state.nav_win = nil
    return nil
  end
  local wins = vim.api.nvim_tabpage_list_wins(tab)
  if state.nav_win and real_file_win(state.nav_win) and vim.tbl_contains(wins, state.nav_win) then
    return state.nav_win
  end
  state.nav_win = nil
  for _, win in ipairs(wins) do
    if real_file_win(win) then
      state.nav_win = win
      return win
    end
  end
  return nil
end

-- Quitting the workspace tab's last file window ends the session, so it asks
-- first: a stray :q should not throw a review away. "Keep" aborts the quit;
-- tree and panel windows never ask, and the prompt stays silent when another
-- file window survives.
local function confirm_workspace_quit()
  if not state.active or workspace_kind() ~= "tab" or not state.config.mode.quit_confirm then
    return
  end
  local tab = state.workspace_tab
  if not tab or not vim.api.nvim_tabpage_is_valid(tab) then
    return
  end
  local current = vim.api.nvim_get_current_win()
  if not real_file_win(current) or vim.api.nvim_win_get_tabpage(current) ~= tab then
    return
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if win ~= current and real_file_win(win) then
      return
    end
  end
  if
    vim.fn.confirm(
      "This is the review's last window: quitting ends it (drafts are kept).",
      "&Stop the review\n&Keep reviewing",
      2
    ) ~= 1
  then
    error("Review Mode: quit cancelled")
  end
end

-- The workspace tab is the review: its last file window quitting, or the tab
-- itself going away, ends the session the same as :ReviewModeStop. A leftover
-- tree or panel then cannot hold a zombie session open.
local function maybe_stop_workspace()
  if not state.active or workspace_kind() ~= "tab" or not state.workspace_tab then
    return
  end
  if vim.api.nvim_tabpage_is_valid(state.workspace_tab) then
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(state.workspace_tab)) do
      if real_file_win(win) then
        return
      end
    end
  end
  teardown()
  vim.notify("Review Mode stopped")
end

local function close_workspace()
  local tab = state.workspace_tab
  state.workspace_tab = nil
  state.nav_win = nil
  if tab and vim.api.nvim_tabpage_is_valid(tab) and #vim.api.nvim_list_tabpages() > 1 then
    pcall(vim.cmd, vim.api.nvim_tabpage_get_number(tab) .. "tabclose")
  end

  local return_tab = state.return_tab
  state.return_tab = nil
  if return_tab and vim.api.nvim_tabpage_is_valid(return_tab) then
    pcall(vim.api.nvim_set_current_tabpage, return_tab)
  end
end

-- the review keeps its own tabpage, so stepping out is a tab switch and the
-- review layout survives it
local function focus_workspace()
  if workspace_kind() ~= "tab" then
    return
  end

  if not state.workspace_tab or not vim.api.nvim_tabpage_is_valid(state.workspace_tab) then
    state.return_tab = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    state.workspace_tab = vim.api.nvim_get_current_tabpage()
    state.nav_win = vim.api.nvim_get_current_win()
    return
  end

  state.return_tab = vim.api.nvim_get_current_tabpage()
  pcall(vim.api.nvim_set_current_tabpage, state.workspace_tab)
end

local function leave_workspace()
  if workspace_kind() ~= "tab" then
    return
  end

  if state.return_tab and vim.api.nvim_tabpage_is_valid(state.return_tab) then
    pcall(vim.api.nvim_set_current_tabpage, state.return_tab)
  end
end

local function jump_changed_file(delta)
  if not ensure_active() then
    return
  end

  if not state.maps_loaded then
    vim.notify("Review Mode: changed files are still loading", vim.log.levels.INFO)
    return
  end

  if #state.file_order == 0 then
    return
  end

  local index = current_file_index() or (delta > 0 and 0 or 1)
  local next_index = index
  for _ = 1, #state.file_order do
    next_index = ((next_index - 1 + delta) % #state.file_order) + 1
    if not (state.file_stats[state.file_order[next_index]] or {}).binary then
      break
    end
  end
  local path = state.file_order[next_index]
  jump_to_path(path, first_hunk_line(path))
  prefetch_focused_path(path)
  maybe_with_hunks(path, function()
    if current_relpath() == path then
      jump_to_path(path, first_hunk_line(path))
    end
  end)
end

local function jump_hunk(delta)
  if not ensure_active() then
    return
  end

  if not state.maps_loaded then
    vim.notify("Review Mode: changed files are still loading", vim.log.levels.INFO)
    return
  end

  local path = review_relpath()
  local hunks = path and state.hunks[path] or nil
  if path and not state.hunks_loaded[path] then
    prefetch_focused_path(path)
    maybe_with_hunks(path, function()
      if current_relpath() == path then
        jump_hunk(delta)
      end
    end)
    return
  end

  if not hunks or #hunks == 0 then
    jump_changed_file(delta)
    return
  end

  local current_line = vim.api.nvim_win_get_cursor(0)[1]
  local keys = state.hunk_hashes[path] or {}
  -- a viewed hunk (when asked) or one that only moves code has nothing new
  local function skipped(index)
    return (state.config.viewed.skip_viewed_hunks and viewed_state.is_hunk_viewed(path, keys[index]))
      or moved.skip_hunk(path, hunks[index])
  end
  if delta > 0 then
    for index, hunk_line in ipairs(hunks) do
      if hunk_line > current_line and not skipped(index) then
        jump_to_path(path, hunk_line)
        return
      end
    end
  else
    for index = #hunks, 1, -1 do
      local hunk_line = hunks[index]
      if hunk_line < current_line and not skipped(index) then
        jump_to_path(path, hunk_line)
        return
      end
    end
  end

  jump_changed_file(delta)
end

local function jump_comment(delta, unresolved_only)
  if not ensure_active() then
    return
  end

  if not state.config.comments.enabled then
    vim.notify("Review Mode comments are disabled", vim.log.levels.WARN)
    return
  end

  if vim.tbl_isempty(state.comments) then
    github.hydrate_comments()
    github.load_comments_async()
  end

  local positions = comment_positions(unresolved_only)
  if #positions == 0 then
    vim.notify(
      state.comments_loading and "Review Mode comments are still loading"
        or (unresolved_only and "No unresolved threads" or "No PR comments loaded"),
      vim.log.levels.INFO
    )
    return
  end

  local path = review_relpath()
  local current_line = vim.api.nvim_win_get_cursor(0)[1]
  local current_index = current_file_index(path) or (delta > 0 and 0 or math.huge)
  local target = nil

  if delta > 0 then
    for _, position in ipairs(positions) do
      local index = state.file_index[position.path] or math.huge
      if index > current_index or (index == current_index and position.line > current_line) then
        target = position
        break
      end
    end
    target = target or positions[1]
  else
    for index = #positions, 1, -1 do
      local position = positions[index]
      local file_index = state.file_index[position.path] or 0
      if file_index < current_index or (file_index == current_index and position.line < current_line) then
        target = position
        break
      end
    end
    target = target or positions[#positions]
  end

  jump_to_path(target.path, target.line)
end

function set_gitsigns_base()
  if not state.config.gitsigns.enabled then
    return
  end

  state.gitsigns_base_applied = true
  vim.schedule(function()
    local ok, gitsigns = pcall(require, "gitsigns")
    if ok and gitsigns.change_base then
      gitsigns.change_base(core.base_rev(), true, function()
        if state.active then
          prefetch_current_buffer(0)
        end
      end)
      return
    end
    pcall(vim.cmd, "Gitsigns change_base " .. core.base_rev() .. " --global")
  end)
end

local function reset_gitsigns_base()
  if not state.gitsigns_base_applied then
    return
  end

  state.gitsigns_base_applied = false
  vim.schedule(function()
    local ok, gitsigns = pcall(require, "gitsigns")
    if ok and gitsigns.change_base then
      gitsigns.change_base(nil, true)
      return
    end
    pcall(vim.cmd, "Gitsigns change_base --global")
  end)
end

-- The forge's file count names the PR's own base: a disagreement means the
-- checkout's base ref has moved on since it was fetched. Runs once both
-- inputs exist — the file map and the PR's metadata land on different async
-- paths, so each arrival site calls it.
local function warn_stale_base()
  if
    not state.files_loaded
    or not state.forge_file_count
    or state.forge_count_warned
    or #state.file_order == state.forge_file_count
  then
    return
  end
  state.forge_count_warned = true
  vim.notify(
    string.format(
      "Review Mode: %d files differ locally but the PR reports %d — the base ref may be stale (git fetch?)",
      #state.file_order,
      state.forge_file_count
    ),
    vim.log.levels.WARN
  )
end

local function load_review_async(generation, opts)
  opts = opts or {}
  -- before the maps, not after: the name list makes files changed ahead of the
  -- numstat call, and a stored viewed mark has to be there when they do
  viewed_state.load_viewed_state()
  build_changed_maps_async(generation, function(err)
    if not core.is_current(generation) then
      return
    end

    if err then
      vim.notify("Review Mode: " .. tostring(err), vim.log.levels.ERROR)
      return
    end

    refresh_tree()
    annotate_open_buffers()
    viewed_state.sync_viewed_from_github_async(generation)
    prefetch_current_buffer()
    prefetch_near_path(state.file_order[1])
    start_background_hunk_scan()
    moved.load()
    if opts.open_initial and state.config.auto_open_first_change then
      open_initial_change()
    end

    warn_stale_base()

    vim.notify(M.start_notice())
  end)
end

--- What the review reviews, in one line that fits the command line: a notice
--- that wraps raises a hit-enter prompt, which also stalls anything talking to
--- this Neovim over --server until someone presses Enter. The base is the first
--- thing given up, then the repo.
function M.start_notice(width)
  width = width or vim.v.echospace
  local pr = state.pr or "?"
  local files = string.format("(%d files)", #state.file_order)
  -- a local review's base is a merge-base sha: show enough of it to read
  local base = state.base or "?"
  if #base >= 40 and base:match("^%x+$") then
    base = base:sub(1, 10)
  end
  local candidates = {
    string.format("Review Mode: %s#%s against %s %s", state.repo or "repo", pr, base, files),
    string.format("Review Mode: %s#%s %s", state.repo or "repo", pr, files),
    string.format("Review Mode: #%s %s", pr, files),
  }
  for _, notice in ipairs(candidates) do
    if vim.fn.strdisplaywidth(notice) <= width then
      return notice
    end
  end
  return candidates[#candidates]
end

local function load_metadata_async(generation, callback)
  if state.external_provider then
    return state.external_provider.metadata(providers.context(), callback)
  end
  if state.provider == "gitlab" then
    return require("review_mode.providers.gitlab").load_metadata_async(generation, callback)
  end
  local pending = 2
  local slug_result = nil
  local meta_result = nil
  local first_err = nil

  local function done()
    pending = pending - 1
    if pending > 0 or not core.is_current(generation) then
      return
    end

    if first_err then
      callback(nil, first_err)
      return
    end

    callback({ repo = slug_result, meta = meta_result }, nil)
  end

  repo_slug_async(generation, function(slug, err)
    if not slug and not first_err then
      first_err = err or "could not determine repository"
    end
    slug_result = slug
    done()
  end)

  pr_meta_async(generation, function(meta, err)
    if not meta and not first_err then
      first_err = err or "could not load PR metadata"
    end
    meta_result = meta
    done()
  end)
end

-- The one way a session ends: :ReviewModeStop, a restart while a session is
-- active, and a start that failed all come through here, so none of them
-- leaves a piece behind (keys, the workspace tab, the gitsigns base, the base
-- diff, the panel, vim.g.review_mode) or skips the "stop" subscribers (CI and
-- diagnostics clear, trial suggestions are forgotten).
function teardown()
  M.leave()
  clear_mode_keys()
  clear_session_keys()
  close_workspace()
  state.workspace = nil
  core.next_generation()
  reset_gitsigns_base()
  state.active = false
  state.in_mode = false
  state.metadata_loaded = false
  state.repo = nil
  state.host = nil
  state.pr = nil
  state.base = nil
  state.base_ref = nil
  state.forge_file_count = nil
  state.head = nil
  state.head_ref = nil
  state.local_store = nil
  state.head_log_path = nil
  state.head_log_stamp = nil
  viewed_state.flush()
  core.reset_review_data()
  diff.close_old_view()
  panel.close_panel({ confirm = false })
  annotate_open_buffers()
  refresh_tree()
  announce("stop")
  -- after the event, which still reports where the session was
  state.root = nil
  state.provider = nil
  state.external_provider, state.scm = nil, nil
end

--- opts (all optional; no opts keeps the env/`gh` discovery):
---   root, repo, pr, base, head  the session's context, instead of env/`gh`
---   host                        the forge's host (a URL target's), for `GH_HOST`/glab
---   base_ref                    the ref the base is read from, instead of <remote>/<base>
---   workspace                   "tab" | "inplace", overriding mode.workspace
---   provider                    "github" | "gitlab" | "local", instead of auto
---   local_args                  `:ReviewModeLocal` arguments, for provider "local"
function M.start(opts)
  opts = opts or {}
  local root, root_err = opts.root, nil
  if not root then
    root, root_err = util.repo_root()
  end
  if not root then
    vim.notify("Review Mode: " .. tostring(root_err or "not in a git repo"), vim.log.levels.ERROR)
    return
  end

  -- a restart ends the running session first, exactly as :ReviewModeStop does,
  -- so its keys are not captured as the user's and nothing of it carries over —
  -- provider selection below probes the remotes as they are now, not as the old
  -- session left them
  if state.active then
    teardown()
  end

  -- Local reviews ---------------------------------------------------------------
  -- A local review has no forge to ask, so its refs and its comment store are
  -- worked out here, up front, and the rest of start-up runs unchanged.
  local provider = opts.provider or require("review_mode.providers").select(root, opts.repo)
  if provider == "local" and not opts.local_store then
    local resolved, resolve_err = require("review_mode.providers.local").resolve(opts.local_args or {}, root)
    if not resolved then
      vim.notify("Review Mode: " .. tostring(resolve_err), vim.log.levels.ERROR)
      return
    end
    opts = vim.tbl_extend("force", resolved, { workspace = opts.workspace })
  end
  -- End local reviews -----------------------------------------------------------

  state.root = root
  state.active = true
  state.in_mode = state.config.mode.enabled
  state.metadata_loaded = false
  state.repo = opts.repo or util.env_value("GH_REVIEW_REPO")
  state.host = opts.host
  state.pr = opts.pr and tostring(opts.pr) or util.env_value("GH_REVIEW_PR")
  state.base = opts.base or util.env_value("GH_REVIEW_BASE")
  state.head = opts.head or util.env_value("GH_REVIEW_HEAD")
  state.workspace = opts.workspace
  state.head_ref = opts.head_ref
  state.base_ref = opts.base_ref
  state.local_store = opts.local_store
  state.provider = provider
  local ready, provider_err = providers.configure(root, provider)
  if not ready then
    teardown()
    vim.notify(tostring(provider_err), vim.log.levels.ERROR)
    return
  end
  if state.external_provider then
    local prefix = state.external_provider.env_prefix or "REVIEW_MODE_"
    state.repo = opts.repo or util.env_value(prefix .. "REPO")
    state.pr = opts.pr or state.scm.pr or util.env_value(prefix .. "PR")
    state.base = opts.base or util.env_value(prefix .. "BASE")
    state.head = opts.head or util.env_value(prefix .. "HEAD")
  end
  if state.provider == "gitlab" then
    require("review_mode.providers.gitlab").apply_env()
  end
  local generation = core.next_generation()
  core.reset_review_data()
  diff.close_old_view()
  if state.in_mode then
    apply_mode_keys()
  end
  apply_session_keys()
  focus_workspace()
  if opts.root and state.workspace_tab == vim.api.nvim_get_current_tabpage() then
    -- tab-local, so the rest of the editor keeps its own cwd
    vim.cmd.tcd(vim.fn.fnameescape(root))
  end
  head_watch.start(generation)
  announce("start")

  local review_loading_started = false
  local seeded_key = nil
  if state.base then
    review_loading_started = true
    set_gitsigns_base()
    github.load_comments_async()
    load_review_async(generation, { open_initial = true })
  else
    vim.notify("Review Mode: loading PR metadata")
    if state.provider ~= "local" then
      seeded_key = github.hydrate_for_branch(root)
    end
  end

  -- Local reviews: the refs are already resolved and there is nothing to ask.
  if state.provider == "local" then
    state.metadata_loaded = true
    return
  end

  load_metadata_async(generation, function(result, err)
    if not core.is_current(generation) then
      return
    end

    if not result then
      if review_loading_started then
        state.metadata_loaded = true
        vim.notify(
          "Review Mode metadata refresh failed: " .. tostring(err or "could not load PR metadata"),
          vim.log.levels.WARN
        )
        return
      end
      -- start installed its keys, workspace and cached comments before it knew
      -- it would fail; a session that never started must leave none of it
      local failed_root, failed_provider = state.root, state.provider
      teardown()

      -- No PR for this branch is an answer, not a failure, so review it
      -- locally. Only that answer: anything else (auth, network, a named PR
      -- that does not exist) still reports, since falling back then would
      -- review a branch that has a PR without its comments.
      local providers = require("review_mode.providers")
      if
        state.config.no_pr == "local"
        and not util.env_value(failed_provider == "gitlab" and "GL_REVIEW_MR" or "GH_REVIEW_PR")
        and providers.is_no_pr(err)
      then
        local branch = util.system({ "git", "branch", "--show-current" }, { cwd = failed_root }) or "this branch"
        vim.notify(
          string.format(
            'Review Mode: no PR for "%s", reviewing it locally (:ReviewModeLocal @{u} diffs your upstream)',
            branch
          )
        )
        -- deferred: restarting from inside start's own callback re-enters it
        vim.schedule(function()
          M.review_local({})
        end)
        return
      end

      vim.notify("Review Mode: " .. tostring(err or "could not load PR metadata"), vim.log.levels.ERROR)
      return
    end

    local meta = result.meta or {}
    state.repo = state.repo or result.repo
    state.pr = state.external_provider and tostring(meta.number)
      or state.pr
      or tostring(meta.number or util.env_value("GH_REVIEW_PR") or "")
    state.base = state.base or meta.baseRefName or "main"
    state.head = state.external_provider and meta.headRefOid or state.head or meta.headRefOid
    state.forge_file_count = meta.changedFiles
    warn_stale_base()
    state.metadata_loaded = true
    if state.provider == "github" then
      github.remember_branch(root)
    end
    if seeded_key and seeded_key ~= core.cache_key() then
      -- the branch moved to another PR: drop what was drawn from the old one
      state.comments, state.comment_threads = {}, {}
    end

    viewed_state.load_viewed_state()
    schedule_comments_ui_refresh()
    viewed_state.sync_viewed_from_github_async(generation)
    github.load_comments_async()
    require("review_mode.ci").load_async()
    if not review_loading_started then
      set_gitsigns_base()
      load_review_async(generation, { open_initial = true })
    end
  end)
end

function M.enter()
  if not state.active then
    M.start()
    return
  end

  if state.in_mode then
    return
  end

  state.in_mode = true
  if state.config.mode.enabled then
    apply_mode_keys()
  end
  focus_workspace()
  if state.config.mode.gitsigns_follows then
    set_gitsigns_base()
  end
  if not state.config.mode.signs_when_out then
    annotate_open_buffers()
  end
  if state.config.panel.auto_open then
    panel.open_panel()
  end
  announce("enter")
end

function M.leave()
  if not state.in_mode then
    return
  end

  state.in_mode = false
  clear_mode_keys()
  leave_workspace()
  if state.config.mode.gitsigns_follows then
    reset_gitsigns_base()
  end
  if not state.config.mode.signs_when_out then
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
      clear_buffer_marks(bufnr)
    end
    refresh_tree()
  end
  announce("leave")
end

--- A pull request or merge request named on the command line or the API:
--- `6725`, `pr:6725`, `mr:12`, `owner/repo#6725`, `group/proj!12`, or a
--- pull/merge-request URL.
---
--- A URL says which forge it lives on, so it overrides provider detection:
--- `/pull/` selects "github" and `/-/merge_requests/` "gitlab", with the host
--- following for `GH_HOST`/`glab --hostname` (an Enterprise or self-hosted
--- instance needs nothing else). The repo is kept only when the target names
--- one; a bare number reviews in the repository the session would have
--- resolved anyway, and the same number is the MR iid under a GitLab provider.
local function parse_target(arg)
  local number = arg:match("^pr:(%d+)$") or arg:match("^mr:(%d+)$") or arg:match("^(%d+)$")
  if number then
    return { pr = tonumber(number) }
  end
  local host, repo, pull = arg:match("^https?://([^/]+)/(.-)/pull/(%d+)[/?#]?[^%s]*$")
  if pull then
    return { pr = tonumber(pull), repo = repo, provider = "github", host = host }
  end
  host, repo, pull = arg:match("^https?://([^/]+)/(.-)/%-/merge_requests/(%d+)[/?#]?[^%s]*$")
  if pull then
    return { pr = tonumber(pull), repo = repo, provider = "gitlab", host = host }
  end
  -- `group/proj!12` is GitLab's own spelling; the host stays the checkout's
  repo, pull = arg:match("^([%w%._%-]+/[%w%._%-/]+)!(%d+)$")
  if pull then
    return { pr = tonumber(pull), repo = repo, provider = "gitlab" }
  end
  repo, pull = arg:match("^([%w%._%-]+/[%w%._%-/]+)#(%d+)$")
  if pull then
    return { pr = tonumber(pull), repo = repo }
  end
  return nil, string.format('unrecognized target "%s" (a number, pr:<n>, mr:<n>, repo#<n> or a PR/MR URL)', arg)
end

function M.toggle(target)
  -- a named target always starts a review of it; an active session ends first
  if target and target ~= "" then
    local parsed, parse_err = parse_target(target)
    if not parsed then
      vim.notify("Review Mode: " .. parse_err, vim.log.levels.ERROR)
      return
    end
    M.start(parsed)
    return
  end

  if not state.active then
    M.start()
    return
  end

  if state.in_mode then
    M.leave()
    return
  end

  M.enter()
end

function M.is_in_mode()
  return state.in_mode
end

function M.statusline()
  if not state.active then
    return ""
  end

  local viewed = 0
  for _, path in ipairs(state.file_order) do
    if state.viewed[path] then
      viewed = viewed + 1
    end
  end

  -- how much of the change is reviewed, by lines, beside the file count
  local percent = api.review_percent()

  -- a local review's pr is a ref key, so "repo#feat-x" would read as a PR
  if state.provider == "local" then
    return string.format(
      "%s local %s@%s %d%% %d/%d",
      state.in_mode and "REVIEW" or "review",
      state.repo or "?",
      state.pr or "?",
      percent,
      viewed,
      #state.file_order
    )
  end

  return string.format(
    "%s %s#%s %d%% %d/%d",
    state.in_mode and "REVIEW" or "review",
    state.repo or "?",
    state.pr or "?",
    percent,
    viewed,
    #state.file_order
  )
end

local mode_names = {
  n = "NORMAL",
  no = "O-PENDING",
  v = "VISUAL",
  V = "V-LINE",
  ["\22"] = "V-BLOCK",
  s = "SELECT",
  S = "S-LINE",
  ["\19"] = "S-BLOCK",
  i = "INSERT",
  R = "REPLACE",
  c = "COMMAND",
  r = "PROMPT",
  ["!"] = "SHELL",
  t = "TERMINAL",
}

--- Text for a statusline mode slot.
---
--- The review layer sits on top of normal mode rather than replacing it, so
--- this reads "REVIEW" while the layer is live and you are in normal mode, and
--- "REVIEW INSERT" once you step into another mode, keeping both contexts
--- visible. Outside the mode it is just the usual mode name, so it can stand in
--- for a statusline's own mode component.
function M.mode_text(opts)
  opts = opts or {}
  local mode = vim.fn.mode()
  local name = mode_names[mode] or mode_names[mode:sub(1, 1)] or mode:upper()
  if vim.g.review_mode ~= "mode" then
    return name
  end

  local label = opts.label or "REVIEW"
  if mode == "n" then
    return label
  end
  return label .. (opts.separator or " ") .. name
end

function M.stop()
  -- nothing to stop: no event, no "stopped"
  if not state.active then
    return
  end
  teardown()
  vim.notify("Review Mode stopped")
end

function M.refresh()
  if not state.active then
    M.start()
    return
  end

  if not state.metadata_loaded then
    vim.notify("Review Mode: metadata is still loading", vim.log.levels.INFO)
    return
  end

  local generation = core.next_generation()
  state.comments = {}
  state.comment_threads = {}
  state.comments_loading = false
  diff.close_old_view()
  github.load_comments_async()
  require("review_mode.ci").load_async()
  load_review_async(generation, { open_initial = false })
end

M.old_toggle = diff.old_toggle
M.toggle_diff_layout = diff.toggle_diff_layout
M.toggle_diff_full_file = diff.toggle_diff_full_file
M.toggle_diff_whitespace = diff.toggle_diff_whitespace

--- Whether ]c / [c pass over hunks that only move code (diff.skip_moved).
function M.toggle_skip_moved()
  state.config.diff.skip_moved = not state.config.diff.skip_moved
  vim.notify("Review Mode: ]c " .. (state.config.diff.skip_moved and "skips" or "stops at") .. " moved code")
end

-- In the unified diff buffer a hunk is a run of +/- lines; its rows are not
-- the file's, so the file's hunk lines cannot be used there.
local function jump_unified_change(delta)
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  local body = 1
  while body <= #lines and not lines[body]:find("^@@") do
    body = body + 1
  end
  local function starts_change(row)
    return row > body and lines[row]:find("^[-+]") and not lines[row - 1]:find("^[-+]")
  end
  local row = vim.api.nvim_win_get_cursor(0)[1] + delta
  while row >= 1 and row <= #lines do
    if starts_change(row) then
      vim.api.nvim_win_set_cursor(0, { row, 0 })
      return
    end
    row = row + delta
  end
end

-- In a diff window ]c already means "next change"; leave that to Vim.
function M.next_hunk()
  if vim.wo.diff then
    return vim.cmd("normal! " .. vim.v.count1 .. "]c")
  end
  if state.old_layout == "unified" and vim.api.nvim_get_current_buf() == state.old_buf then
    return jump_unified_change(1)
  end
  jump_hunk(1)
end

function M.prev_hunk()
  if vim.wo.diff then
    return vim.cmd("normal! " .. vim.v.count1 .. "[c")
  end
  if state.old_layout == "unified" and vim.api.nvim_get_current_buf() == state.old_buf then
    return jump_unified_change(-1)
  end
  jump_hunk(-1)
end

M.next_change = M.next_hunk
M.prev_change = M.prev_hunk

function M.next_comment()
  jump_comment(1)
end

function M.prev_comment()
  jump_comment(-1)
end

-- the author's worklist: ]r stops at resolved threads too
function M.next_unresolved()
  jump_comment(1, true)
end

function M.prev_unresolved()
  jump_comment(-1, true)
end

function M.rerequest_review()
  require("review_mode.author").rerequest()
end

function M.next_file()
  jump_changed_file(1)
end

function M.prev_file()
  jump_changed_file(-1)
end

function M.set_viewed(path, viewed)
  if not ensure_active() or not state.config.viewed.enabled then
    return false
  end

  path = path or review_relpath()
  if not path or not state.files[path] then
    return false
  end

  viewed = viewed ~= false
  viewed_state.set_viewed_path(path, viewed)
  viewed_state.persist_viewed_path(path)
  viewed_state.sync_viewed_path_to_github_async(path, viewed)
  schedule_comments_ui_refresh()
  return true
end

function M.toggle_viewed(path)
  if not ensure_active() then
    return
  end

  if not state.config.viewed.enabled then
    vim.notify("Review Mode viewed state is disabled", vim.log.levels.WARN)
    return
  end

  path = path or review_relpath()
  if not path or not state.files[path] then
    vim.notify("Review Mode viewed state: current buffer is not a changed PR file", vim.log.levels.WARN)
    return
  end

  local viewed = not state.viewed[path]
  viewed_state.set_viewed_path(path, viewed)
  viewed_state.persist_viewed_path(path)
  viewed_state.sync_viewed_path_to_github_async(path, viewed)
  schedule_comments_ui_refresh()
  vim.notify((viewed and "Marked viewed: " or "Marked unviewed: ") .. path, vim.log.levels.INFO)
end

function M.mark_viewed(path, opts)
  opts = opts or {}
  if not ensure_active() then
    return false
  end

  if not state.config.viewed.enabled then
    vim.notify("Review Mode viewed state is disabled", vim.log.levels.WARN)
    return false
  end

  path = path or review_relpath()
  if not path or not state.files[path] then
    vim.notify("Review Mode viewed state: current buffer is not a changed PR file", vim.log.levels.WARN)
    return false
  end

  viewed_state.set_viewed_path(path, true)
  viewed_state.persist_viewed_path(path)
  viewed_state.sync_viewed_path_to_github_async(path, true)
  schedule_comments_ui_refresh()
  if not opts.silent then
    vim.notify("Marked viewed: " .. path, vim.log.levels.INFO)
  end
  return true
end

local function jump_next_unviewed_file()
  if #state.file_order == 0 then
    return
  end

  local start_index = current_file_index() or 0
  for offset = 1, #state.file_order do
    local index = ((start_index - 1 + offset) % #state.file_order) + 1
    local path = state.file_order[index]
    if not state.viewed[path] then
      jump_to_path(path, first_hunk_line(path))
      prefetch_focused_path(path)
      maybe_with_hunks(path, function(hunks)
        if current_relpath() == path then
          jump_to_path(path, hunks[1] or 1)
        end
      end)
      return
    end
  end

  vim.notify("No unviewed PR files remaining", vim.log.levels.INFO)
end

function M.mark_viewed_next()
  if M.mark_viewed(nil, { silent = true }) then
    jump_next_unviewed_file()
  end
end

--- Toggle the hunk under the cursor (the last one starting at or above it).
-- Narrow nvim-tree to the changed files (optionally by viewed state or open
-- threads). No argument cycles off -> all -> unviewed -> commented -> off.
function M.tree_filter(name)
  if not util.ensure_active() then
    return
  end
  if name == nil or name == "" then
    M.cycle_tree_filter()
    return
  end
  if not api.set_tree_filter(name) then
    vim.notify("Review Mode: unknown tree filter " .. name, vim.log.levels.ERROR)
    return
  end
  vim.notify("Review Mode: file tree " .. (api.tree_filter() or "off"), vim.log.levels.INFO)
end

function M.cycle_tree_filter()
  local order = { "all", "unviewed", "commented" }
  local current = api.tree_filter()
  local next_filter
  if current == nil then
    next_filter = order[1]
  else
    for index, name in ipairs(order) do
      if name == current then
        next_filter = order[index + 1]
      end
    end
  end
  M.tree_filter(next_filter or "off")
end

function M.toggle_hunk_viewed()
  if not ensure_active() then
    return
  end

  if not state.config.viewed.enabled then
    vim.notify("Review Mode viewed state is disabled", vim.log.levels.WARN)
    return
  end

  local path = current_relpath()
  if not path or not state.files[path] then
    vim.notify("Review Mode viewed state: current buffer is not a changed PR file", vim.log.levels.WARN)
    return
  end

  maybe_with_hunks(path, function(hunks)
    local cursor = vim.api.nvim_win_get_cursor(0)[1]
    local index = nil
    for candidate, line in ipairs(hunks) do
      if line <= cursor then
        index = candidate
      end
    end
    local key = index and (state.hunk_hashes[path] or {})[index]
    if not key then
      vim.notify("Review Mode: no hunk under the cursor", vim.log.levels.WARN)
      return
    end

    local viewed = not viewed_state.is_hunk_viewed(path, key)
    viewed_state.set_hunk_viewed(path, key, viewed)
    local done, total = viewed_state.hunk_progress(path)

    -- The file follows its hunks through the same path as <leader>rv, so GitHub
    -- sync sees it exactly as a manual toggle. Only a hunk toggle moves it:
    -- un-viewing a file by hand stays until a hunk toggle completes it again.
    if viewed and done == total and not state.viewed[path] then
      M.set_viewed(path, true)
      vim.notify("All hunks viewed: marked " .. path .. " viewed", vim.log.levels.INFO)
      return
    elseif not viewed and state.viewed[path] then
      M.set_viewed(path, false)
      vim.notify("Hunk unviewed: marked " .. path .. " unviewed", vim.log.levels.INFO)
      return
    end

    vim.notify(
      string.format("Hunk %s: %d/%d hunks viewed in %s", viewed and "viewed" or "unviewed", done, total, path),
      vim.log.levels.INFO
    )
  end)
end

function M.clear_viewed()
  if not ensure_active() then
    return
  end

  -- with sync on, GitHub has to hear about it too, or the next pull brings
  -- every mark back: queue an unmark for each file marked or queued as marked
  local unmark = {}
  if state.config.viewed.sync then
    for path in pairs(vim.tbl_extend("force", {}, state.viewed, state.viewed_sync_queue)) do
      unmark[path] = false
    end
  end
  state.hunk_viewed = {}
  state.viewed = {}
  state.viewed_sync_queue = unmark
  viewed_state.persist_viewed_state()
  schedule_comments_ui_refresh()
  viewed_state.flush_viewed_sync()
  vim.notify("Cleared PR viewed state" .. (next(unmark) and ", unmarking it on GitHub" or ""))
end

function M.sync_viewed()
  if not ensure_active() then
    return
  end

  if not state.config.viewed.enabled then
    vim.notify("Review Mode viewed state is disabled", vim.log.levels.WARN)
    return
  end

  viewed_state.sync_viewed_from_github_async(state.generation, true, true)
  viewed_state.flush_viewed_sync()
end

function M.toggle_viewed_sync()
  state.config.viewed.sync = not state.config.viewed.sync
  vim.notify("Review Mode GitHub viewed sync " .. (state.config.viewed.sync and "enabled" or "disabled"))
  if state.config.viewed.sync and state.active then
    -- marks made while sync was off are pushed, not replaced by GitHub's
    viewed_state.sync_viewed_from_github_async(state.generation, false, true)
  end
end

function M.toggle_viewed_feature()
  state.config.viewed.enabled = not state.config.viewed.enabled
  if state.config.viewed.enabled then
    if state.active then
      viewed_state.load_viewed_state()
      viewed_state.sync_viewed_from_github_async(state.generation)
    end
  else
    state.viewed = {}
  end

  schedule_comments_ui_refresh()
  vim.notify("Review Mode viewed state " .. (state.config.viewed.enabled and "enabled" or "disabled"))
end

function M.toggle_comments()
  state.config.comments.enabled = not state.config.comments.enabled
  state.comments = {}

  if state.config.comments.enabled then
    github.load_comments_async()
  end

  schedule_comments_ui_refresh()
  vim.notify("Review Mode comments " .. (state.config.comments.enabled and "enabled" or "disabled"))
end

function M.summary()
  if not ensure_active() then
    return
  end

  local viewed_count = 0
  for _, path in ipairs(state.file_order) do
    if state.viewed[path] then
      viewed_count = viewed_count + 1
    end
  end

  local comment_count = 0
  for _, comments in pairs(state.comments) do
    comment_count = comment_count + #comments
  end

  local progress = api.review_progress()

  local queued_sync = 0
  for _ in pairs(state.viewed_sync_queue) do
    queued_sync = queued_sync + 1
  end

  local lines = {
    string.format(
      "Files: %d viewed, %d unviewed, %d total",
      viewed_count,
      #state.file_order - viewed_count,
      #state.file_order
    ),
    string.format("Reviewed: %d%% of changed lines, %d file(s) left", progress.percent, progress.files_left),
    string.format("Lines: +%d -%d", progress.added, progress.removed),
    string.format("Comments: %d", comment_count),
    string.format(
      "Threads: %d total, %d resolved, %d unresolved",
      progress.threads,
      progress.resolved,
      progress.threads - progress.resolved
    ),
    string.format("Viewed sync: %s, %d queued", state.config.viewed.sync and "enabled" or "disabled", queued_sync),
  }

  -- API calls ----------------------------------------------------------------
  -- This line is a rate-limit report. A local review has no rate limit and never
  -- spawns a forge CLI, so the honest thing is to have nothing to say rather
  -- than print zero against a tool the session never intended to use.
  -- api.request_stats() still answers, correctly, zero.
  if state.provider ~= "local" then
    local stats = util.request_stats()
    lines[#lines + 1] =
      string.format("API calls: %d gh invocations, %d answered 304 Not Modified", stats.calls, stats.not_modified)
  end
  -- End API calls --------------------------------------------------------------

  vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO)
end

-- The thread x acts on: the one on the current line, found the way every other
-- line action finds it (api.threads_at), so a resolved thread that still shows
-- its sign can be unresolved from there.
local function thread_on_current_line()
  local path = current_relpath()
  if not path then
    return nil, "current buffer is not under repo root"
  end

  if vim.tbl_isempty(state.comments) then
    github.hydrate_comments()
  end

  local threads = api.threads_at(path, vim.api.nvim_win_get_cursor(0)[1])
  if #threads == 0 then
    return nil, "no PR comment thread on current line"
  end
  return threads[#threads], nil
end

local function set_thread_resolved(resolved, thread_id, callback)
  if not state.repo or not state.pr then
    vim.notify("Review Mode thread: start Review Mode first", vim.log.levels.WARN)
    return
  end

  if not thread_id then
    local target, err = thread_on_current_line()
    if not target then
      vim.notify("Review Mode thread: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    thread_id = target.id
  end

  -- REST-loaded, cache-derived, pending and sending threads have a synthetic id
  -- ("comment:", "rest:", "pending:", "sending:"); no forge issued it, so there
  -- is nothing to resolve. Real ids never hold a colon.
  if tostring(thread_id):find(":", 1, true) then
    local err = "this thread has no review thread id yet (not loaded from GitHub, or not posted)"
    vim.notify("Review Mode thread: " .. err, vim.log.levels.WARN)
    if callback then
      callback(false, err)
    end
    return
  end

  if state.external_provider then
    if not (state.external_provider.capabilities or {}).resolve then
      return providers.unsupported("Resolving review threads", callback)
    end
    return providers.external_write("resolve", { { thread_id = thread_id }, resolved }, callback)
  end
  if state.provider == "gitlab" then
    return require("review_mode.providers.gitlab").set_resolved(thread_id, resolved, callback)
  end
  if state.provider == "local" then
    return require("review_mode.providers.local").set_resolved(thread_id, resolved, callback)
  end

  local field = resolved and "resolveReviewThread" or "unresolveReviewThread"
  local mutation = string.format(
    [[
mutation($threadId: ID!) {
  %s(input: {threadId: $threadId}) {
    thread {
      id
      isResolved
    }
  }
}
]],
    field
  )

  gh_json_async({
    "api",
    "graphql",
    "-f",
    "query=" .. mutation,
    "-F",
    "threadId=" .. thread_id,
  }, function(result, mutation_err)
    if not result then
      vim.notify(
        "Review Mode thread update failed: " .. tostring(mutation_err or "unknown error"),
        vim.log.levels.ERROR
      )
      if callback then
        callback(false, mutation_err)
      end
      return
    end

    api.reload_comments()
    hooks.emit("thread_resolved", { thread_id = thread_id, resolved = resolved })
    vim.notify(resolved and "Resolved PR review thread" or "Unresolved PR review thread")
    if callback then
      callback(true, nil)
    end
  end)
end

function M.resolve_thread(thread_id)
  set_thread_resolved(true, thread_id)
end

--- Resolve the thread on the current line, or unresolve it if it is resolved.
function M.toggle_resolve()
  local target, err = thread_on_current_line()
  if not target then
    vim.notify("Review Mode thread: " .. tostring(err), vim.log.levels.WARN)
    return
  end
  set_thread_resolved(not target.is_resolved, target.id)
end

function M.open_pending()
  require("review_mode.review_buffer").open()
end

function M.unresolve_thread(thread_id)
  set_thread_resolved(false, thread_id)
end

-- Optimistic posting: the comment shows at once, marked sending, and the
-- returned settle(created) swaps it for GitHub's answer -- kept in
-- state.comments until the reload that follows overwrites the list, so it never
-- blinks out. settle(nil) takes it back and keeps the text in the unnamed
-- register, so nothing typed is lost.
local function show_sending(comment)
  local review = require("review_mode.review")
  local generation = state.generation
  comment.user = { login = "you" }
  review.add_sending(comment)
  refresh_comments_ui()
  return function(created)
    review.settle_sending(comment)
    if created and core.is_current(generation) then
      local real = comments_ui.normalize_rest(created)
      real.thread_id = comment.reply_to
      state.comments[comment.path] = vim.list_extend({}, state.comments[comment.path] or {})
      table.insert(state.comments[comment.path], real)
    elseif not created then
      util.keep_text(comment.body)
    end
    refresh_comments_ui()
  end
end

local function post_review_comment(path, start_line, end_line, body, commit_id, callback, settle)
  local args = {
    "api",
    string.format("repos/%s/pulls/%s/comments", state.repo, state.pr),
    "--method",
    "POST",
    "-f",
    "body=" .. body,
    "-f",
    "commit_id=" .. commit_id,
    "-f",
    "path=" .. path,
    "-F",
    "line=" .. tostring(end_line),
    "-F",
    "side=RIGHT",
  }

  if start_line ~= end_line then
    vim.list_extend(args, {
      "-F",
      "start_line=" .. tostring(start_line),
      "-F",
      "start_side=RIGHT",
    })
  end

  gh_json_async(args, function(created, err)
    settle(created)
    if not created then
      vim.notify("Review Mode comment failed: " .. tostring(err or "unknown error"), vim.log.levels.ERROR)
      if callback then
        callback(false, err)
      end
      return
    end

    api.reload_comments()
    local url = util.html_url(created)
    hooks.emit("comment_posted", { kind = "comment", path = path, line = end_line, url = url })
    util.announce_posted(string.format("Submitted PR comment on %s:%d", path, end_line), url)
    if callback then
      callback(true, nil, url)
    end
  end)
end

local function submit_review_comment(path, start_line, end_line, body, callback)
  if state.external_provider then
    return providers.external_write("comment", { path, start_line, end_line, body }, callback)
  end
  if not state.repo or not state.pr then
    vim.notify("Review Mode comment: start Review Mode first", vim.log.levels.WARN)
    if callback then
      callback(false, "no review session")
    end
    return
  end

  if state.provider == "gitlab" then
    return require("review_mode.providers.gitlab").submit_comment(path, start_line, end_line, body, callback)
  end
  if state.provider == "local" then
    return require("review_mode.providers.local").add_comment(
      { path = path, start_line = start_line, end_line = end_line, body = body },
      callback
    )
  end

  local settle = show_sending({
    thread_id = "sending:" .. tostring(vim.uv.hrtime()),
    path = path,
    line = end_line,
    start_line = start_line ~= end_line and start_line or nil,
    body = body,
  })
  if state.head then
    post_review_comment(path, start_line, end_line, body, state.head, callback, settle)
    return
  end

  system_async(
    { "gh", "pr", "view", state.pr, "--json", "headRefOid", "-q", ".headRefOid" },
    { env = util.gh_env() },
    function(commit_id, err)
      if not commit_id then
        settle(nil)
        vim.notify("Review Mode comment: " .. tostring(err or "could not determine PR head SHA"), vim.log.levels.ERROR)
        if callback then
          callback(false, err)
        end
        return
      end

      post_review_comment(path, start_line, end_line, body, commit_id, callback, settle)
    end
  )
end

--- Backing calls for review_mode.api. They take tables and callbacks rather
--- than reading the cursor, so a caller that is not a keymap can use them.
function M.submit_comment(opts, callback)
  opts = opts or {}
  local path = opts.path or current_relpath()
  local body = util.trim(opts.body or "")
  if not path or body == "" then
    if callback then
      callback(false, "path and body are required")
    end
    return false
  end

  local first = tonumber(opts.start_line) or tonumber(opts.line) or 1
  local last = tonumber(opts.end_line) or tonumber(opts.line) or first
  submit_review_comment(path, math.min(first, last), math.max(first, last), body, callback)
  return true
end

function M.submit_reply(opts, callback)
  if state.external_provider then
    opts = opts or {}
    local target = { id = opts.comment_id, thread_id = opts.thread_id }
    if not target.id and not target.thread_id then
      if callback then
        callback(false, "comment_id or thread_id is required")
      end
      return false
    end
    return providers.external_write("reply", { target, opts.body or "" }, callback)
  end
  if state.provider == "gitlab" then
    return require("review_mode.providers.gitlab").submit_reply(opts, callback)
  end
  if state.provider == "local" then
    return require("review_mode.providers.local").submit_reply(opts, callback)
  end
  opts = opts or {}
  local body = util.trim(opts.body or "")
  -- A reply goes to the thread's first comment: GitHub's replies endpoint
  -- takes no replies to replies. Callers may pass any comment of the thread,
  -- or a thread id: search the file they named, and every changed file when
  -- they did not, so opts.path stays optional.
  -- The thread is also where the reply shows while it is sending.
  local comment_id, target = opts.comment_id, nil
  if opts.thread_id or comment_id then
    local paths = opts.path and { opts.path } or state.file_order
    for _, path in ipairs(paths) do
      for _, thread in ipairs(comments_ui.threads(state.comments[path], path)) do
        local holds = false
        for _, comment in ipairs(thread.comments) do
          holds = holds or (comment_id ~= nil and comment.id == comment_id)
        end
        if holds or (opts.thread_id and thread.id == opts.thread_id) then
          comment_id, target = thread.comments[1].id, thread
          break
        end
      end
      if target then
        break
      end
    end
  end

  if not comment_id or body == "" then
    if callback then
      callback(false, "a thread with at least one comment, and a body, are required")
    end
    return false
  end

  local settle = target
    and show_sending({
      thread_id = target.id,
      reply_to = target.id,
      path = target.path,
      line = target.line,
      body = body,
    })
  gh_json_async({
    "api",
    string.format("repos/%s/pulls/%s/comments/%s/replies", state.repo, state.pr, comment_id),
    "--method",
    "POST",
    "-f",
    "body=" .. body,
  }, function(created, err)
    if settle then
      settle(created)
    end
    if not created then
      if callback then
        callback(false, err)
      end
      return
    end
    api.reload_comments()
    local url = util.html_url(created)
    hooks.emit("comment_posted", { kind = "reply", thread_id = opts.thread_id, url = url })
    if callback then
      callback(true, nil, url)
    end
  end)
  return true
end

function M.set_thread_resolved_by_id(thread_id, resolved, callback)
  return set_thread_resolved(resolved, thread_id, callback)
end

function M.with_hunks(path, callback)
  return maybe_with_hunks(path, callback)
end

-- Draft in the thread panel, so the comment is written beside the threads it
-- joins; open_panel hands focus back to this window.
local function compose_in_panel(start_line, end_line)
  if not panel.panel_is_open() then
    panel.open_panel()
  end
  -- range is Vim's count of addresses given (0, 1 or 2), not a line count:
  -- line1..line2 is two addresses, so this reads as ":2,4ReviewModeCompose"
  panel.compose_comment({ range = 2, line1 = start_line, line2 = end_line })
end

function M.comment(command)
  local path = current_relpath()
  if not path then
    vim.notify("Review Mode comment: current buffer is not under repo root", vim.log.levels.WARN)
    return
  end

  -- read the range first: opening the panel leaves visual mode
  local start_line, end_line = util.visual_range(command)

  if state.config.comments.compose == "panel" then
    return compose_in_panel(start_line, end_line)
  end

  vim.ui.input({ prompt = string.format("PR comment %s:%d-%d: ", path, start_line, end_line) }, function(input)
    local body = trim(input or "")
    if body == "" then
      return
    end
    submit_review_comment(path, start_line, end_line, body)
  end)
end

--- The one comment key: reply to the thread on the line, or start a thread
--- when there is none. A visual range always starts one, since a reply has no
--- range of its own. :ReviewModeComment and :ReviewModeReply stay explicit.
function M.comment_or_reply(command)
  local mode = vim.fn.mode()
  if (command and command.range and command.range > 0) or mode == "v" or mode == "V" or mode == "\22" then
    return M.comment(command)
  end

  local path = current_relpath()
  if not path then
    -- the thread panel, which knows its own thread
    return panel.reply()
  end
  -- you changed this line: what you have to say about it is that change
  local edit = api.edit_at(vim.api.nvim_win_get_cursor(0)[1])
  if edit then
    return panel.suggest_edit(edit)
  end
  api.ensure_comments()
  local threads = api.threads_at(path, vim.api.nvim_win_get_cursor(0)[1])
  if #threads == 0 then
    return M.comment(command)
  end
  if #threads == 1 then
    return panel.reply_to(threads[1])
  end

  -- a line can carry several threads; say which, or start another
  local choices = vim.list_extend({}, threads)
  table.insert(choices, "new")
  vim.ui.select(choices, {
    prompt = "Comment on",
    format_item = function(item)
      if item == "new" then
        return "New thread"
      end
      local first = item.comments[1] or {}
      return string.format("Reply to %s: %s", first.author or "?", (first.body or ""):match("[^\n]*"))
    end,
  }, function(choice)
    if choice == "new" then
      M.comment()
    elseif choice then
      panel.reply_to(choice)
    end
  end)
end

function M.suggest(command)
  local path = current_relpath()
  if not path then
    vim.notify("Review Mode suggestion: current buffer is not under repo root", vim.log.levels.WARN)
    return
  end

  -- an edit under the cursor is the suggestion; otherwise draft one over the
  -- range, starting from the lines as they are
  local start_line, end_line = util.visual_range(command)
  local edit = start_line == end_line and api.edit_at(start_line) or nil
  if edit then
    return panel.suggest_edit(edit)
  end
  -- always the panel composer, whatever comments.compose says: a suggestion is
  -- code, and a one-line prompt would post it as a plain comment
  compose_in_panel(start_line, end_line)
  panel.composer_suggest()
end

--- Queue your edits as pending suggestions, and undo the edits. Messages can be
--- added in the pending review before it is submitted. opts.all takes every
--- file the PR changes that you edited, not just the current one.
function M.suggest_edits(opts)
  local all = opts and opts.all
  local path = current_relpath()
  if not all and not path then
    vim.notify("Review Mode suggestion: current buffer is not under repo root", vim.log.levels.WARN)
    return
  end

  local edits = require("review_mode.edits")
  local files, outside_pr = edits.edited_files(not all and { buf = vim.api.nvim_get_current_buf() } or nil)
  -- a buffer loaded only to read its edits goes again if none were queued:
  -- a cancelled batch should leave the buffer list as it found it
  local function drop(file)
    if file.created then
      pcall(vim.api.nvim_buf_delete, file.buf, {})
    end
  end
  local total, ready, counts = 0, 0, {}
  for _, file in ipairs(files) do
    local found = api.edits({ buf = file.buf })
    file.ready = vim.tbl_filter(function(edit)
      return edit.in_diff
    end, found)
    total, ready = total + #found, ready + #file.ready
    if #found > 0 then
      local outside = #found - #file.ready
      counts[#counts + 1] = string.format(
        "  %s: %d%s",
        file.path,
        #file.ready,
        outside > 0 and string.format(" (%d outside the PR diff)", outside) or ""
      )
    end
  end
  -- another file's edits cannot be suggested: say so, and leave them be
  local not_in_pr = #outside_pr > 0 and ("\nNot in the PR, left alone: " .. table.concat(outside_pr, ", ")) or ""
  local where = all and "the PR's files" or path
  if ready == 0 then
    vim.notify(
      (
        total == 0 and ("No edits in " .. where .. " to suggest")
        or string.format("Your %d edit(s) in %s are all outside the PR diff", total, where)
      ) .. not_in_pr,
      vim.log.levels.WARN
    )
    vim.tbl_map(drop, files)
    return
  end

  local prompt = string.format(
    "Queue %d suggestion%s from your edits in %s into the pending review, and undo those edits?%s",
    ready,
    ready == 1 and "" or "s",
    all and string.format("%d file(s)", #counts) or path,
    total > ready and string.format("\n(%d outside the PR diff stay as edits.)", total - ready) or ""
  )
  if all then
    prompt = prompt .. "\n" .. table.concat(counts, "\n") .. not_in_pr
  end
  if vim.fn.confirm(prompt, "&Queue\n&Cancel", 2) ~= 1 then
    vim.tbl_map(drop, files)
    return
  end

  local queued, written, unsaved, failed = 0, {}, {}, {}
  for _, file in ipairs(files) do
    -- bottom-up, so undoing one edit never moves the rows of those above it
    local undone, queued_here = 0, 0
    for index = #file.ready, 1, -1 do
      local edit = file.ready[index]
      local draft, err = api.add_pending({
        path = file.path,
        start_line = edit.start_line,
        end_line = edit.end_line,
        body = api.edit_suggestion_body(edit),
      })
      if draft then
        undone = undone + (api.undo_edit(edit) and 1 or 0)
        queued, queued_here = queued + 1, queued_here + 1
      else
        vim.notify("Review Mode pending: " .. tostring(err), vim.log.levels.ERROR)
      end
    end
    -- a saved edit is on disk too: now that it is a suggestion, the file goes
    -- back to HEAD there as well, unless the buffer holds other unsaved work
    -- that a write would take with it
    if undone > 0 and file.saved and not file.clean then
      unsaved[#unsaved + 1] = file.path
    elseif undone > 0 and file.saved then
      local ok, err = pcall(vim.api.nvim_buf_call, file.buf, function()
        -- write!: clean already checked the disk holds what the buffer held
        vim.cmd("silent write!")
      end)
      -- a failed write is not unsaved work of yours: say what went wrong
      table.insert(ok and written or failed, ok and file.path or (file.path .. " (" .. tostring(err) .. ")"))
    end
    if queued_here == 0 then
      drop(file)
    end
  end
  vim.notify(
    string.format("Queued %d suggestion(s) from your edits; :ReviewModePending to add messages", queued)
      .. (#written > 0 and ("\nWrote back: " .. table.concat(written, ", ")) or "")
      .. (#unsaved > 0 and ("\nLeft unsaved, the buffer has other unsaved changes: " .. table.concat(unsaved, ", ")) or "")
      .. (#failed > 0 and ("\nCould not write back, left modified: " .. table.concat(failed, ", ")) or "")
      .. not_in_pr,
    #failed > 0 and vim.log.levels.WARN or nil
  )
end

function M.open_browser()
  pr_url_async(function(url, err)
    if not url then
      vim.notify("Review Mode browser: " .. tostring(err or "could not determine PR URL"), vim.log.levels.ERROR)
      return
    end

    util.open_url(url)
  end)
end

function M.copy_url()
  pr_url_async(function(url, err)
    if not url then
      vim.notify("Review Mode URL: " .. tostring(err or "could not determine PR URL"), vim.log.levels.ERROR)
      return
    end

    vim.fn.setreg('"', url)
    pcall(vim.fn.setreg, "+", url)
    vim.notify("Copied PR URL: " .. url)
  end)
end

function M.checks()
  if state.provider == "gitlab" or state.provider == "local" then
    return require("review_mode.providers").unsupported("PR checks")
  end
  local args = { "gh", "pr", "checks" }
  local pr = active_pr_arg()
  if pr then
    args[#args + 1] = pr
  end
  local request = state.external_provider
      and function(_, _, callback)
        local plugin = state.external_provider
        if plugin.checks then
          return plugin.checks(providers.context(), callback)
        end
        local argv = require("review_mode.scm").command(state.scm, plugin, { "pr", "checks", tostring(state.pr) })
        return system_async(argv, { raw = true }, callback)
      end
    or system_async
  request(args, { raw = true, env = util.gh_env() }, function(stdout, err)
    if not stdout then
      vim.notify("Review Mode checks: " .. tostring(err or "could not load checks"), vim.log.levels.ERROR)
      return
    end

    local lines = vim.split(vim.trim(stdout), "\n", { plain = true })
    if #lines == 0 or (#lines == 1 and lines[1] == "") then
      lines = { "No PR checks found" }
    end
    util.open_lines_preview(lines, "text")
  end)
end

function M.status()
  if state.provider == "gitlab" or state.provider == "local" then
    return require("review_mode.providers").unsupported("PR status")
  end
  local args = { "pr", "view" }
  local pr = active_pr_arg()
  if pr then
    args[#args + 1] = pr
  end
  vim.list_extend(args, { "--json", "title,state,isDraft,mergeable,reviewDecision,headRefName,baseRefName,url" })

  local request = state.external_provider
      and function(_, callback)
        state.external_provider.status(providers.context(), callback)
      end
    or gh_json_async
  request(args, function(result, err)
    if not result then
      vim.notify("Review Mode status: " .. tostring(err or "could not load PR status"), vim.log.levels.ERROR)
      return
    end

    local lines = {
      string.format("# %s", result.title or "Pull request"),
      "",
      string.format("State: %s%s", result.state or "unknown", result.isDraft and " draft" or ""),
      string.format("Branch: %s -> %s", result.headRefName or "?", result.baseRefName or "?"),
      string.format("Mergeable: %s", result.mergeable or "unknown"),
      string.format("Review: %s", result.reviewDecision or "none"),
      string.format("URL: %s", result.url or ""),
    }
    util.open_lines_preview(lines, "markdown")
  end)
end

--- Open a changed file at a line. Backing call for review_mode.api.
function M.goto_file(path, line)
  return jump_to_path(path, line)
end

-- Every action, grouped by what you are doing. The picker shows the key bound
-- to an action beside it, so it doubles as the key reference.
function M.action_items()
  local items = {
    -- Comment --
    { category = "Comment", label = "Comment (reply if a thread is here)", run = M.comment_or_reply },
    { category = "Comment", label = "New thread on line/range", run = M.comment },
    { category = "Comment", label = "Suggest change for line/range", run = M.suggest },
    { category = "Comment", label = "Turn my edits in this file into suggestions", run = M.suggest_edits },
    {
      category = "Comment",
      label = "Turn all my edits into suggestions",
      run = function()
        M.suggest_edits({ all = true })
      end,
    },
    { category = "Comment", label = "Edit my comment on line", run = panel.edit_comment },
    { category = "Comment", label = "Delete my comment on line", run = panel.delete_comment },
    {
      category = "Comment",
      label = "React to comment on line",
      run = function()
        panel.react()
      end,
    }, -- Thread --
    { category = "Thread", label = "Toggle thread panel", run = M.toggle_panel },
    { category = "Thread", label = "Show threads on line", run = panel.show_thread },
    { category = "Thread", label = "Resolve / unresolve thread", run = M.toggle_resolve },
    { category = "Thread", label = "Next thread", run = M.next_comment },
    { category = "Thread", label = "Previous thread", run = M.prev_comment },
    { category = "Thread", label = "Next unresolved thread", run = M.next_unresolved },
    { category = "Thread", label = "Previous unresolved thread", run = M.prev_unresolved },
    {
      category = "Thread",
      label = "Threads to quickfix",
      run = function()
        require("review_mode.diagnostics").set_quickfix()
      end,
    },
    {
      category = "Thread",
      label = "Toggle thread diagnostics",
      run = function()
        require("review_mode.diagnostics").toggle()
      end,
    },
    { category = "Thread", label = "Toggle comment signs", run = M.toggle_comments },
    -- Suggestion --
    { category = "Suggest", label = "Apply suggestion on line", run = panel.apply_suggestion },
    {
      category = "Suggest",
      label = "Preview suggestion on line",
      run = function()
        panel.preview_suggestion("inline")
      end,
    },
    {
      category = "Suggest",
      label = "Preview suggestion side by side",
      run = function()
        panel.preview_suggestion("split")
      end,
    },
    { category = "Suggest", label = "Accept all suggestions in file", run = panel.accept_all_suggestions },
    {
      category = "Suggest",
      label = "Revert trial suggestion",
      run = function()
        panel.revert_suggestion(nil)
      end,
    },
    { category = "Suggest", label = "List trial suggestions", run = panel.list_trials },
    { category = "Suggest", label = "Commit trial suggestions, crediting reviewers", run = panel.commit_suggestions },
    -- Files --
    { category = "Files", label = "Changed files", run = M.list_viewed },
    { category = "Files", label = "Grep changed files", run = M.grep },
    {
      category = "Files",
      label = "Grep unviewed files",
      run = function()
        M.grep("unviewed")
      end,
    },
    { category = "Files", label = "Cycle the file tree filter", run = M.cycle_tree_filter },
    { category = "Files", label = "Toggle file viewed", run = M.toggle_viewed },
    { category = "Files", label = "Toggle hunk viewed", run = M.toggle_hunk_viewed },
    { category = "Files", label = "Mark viewed, go to next unviewed", run = M.mark_viewed_next },
    { category = "Files", label = "Next changed file", run = M.next_file },
    { category = "Files", label = "Previous changed file", run = M.prev_file },
    { category = "Files", label = "Next hunk", run = M.next_hunk },
    { category = "Files", label = "Previous hunk", run = M.prev_hunk },
    { category = "Files", label = "Pull viewed state from GitHub", run = M.sync_viewed },
    { category = "Files", label = "Toggle GitHub viewed sync", run = M.toggle_viewed_sync },
    { category = "Files", label = "Clear viewed state", run = M.clear_viewed },
    { category = "Files", label = "Toggle viewed tracking", run = M.toggle_viewed_feature },
    -- Diff --
    { category = "Diff", label = "Toggle base diff", run = M.old_toggle },
    { category = "Diff", label = "Toggle diff layout", run = M.toggle_diff_layout },
    { category = "Diff", label = "Expand / collapse unchanged lines (zR / zM)", run = M.toggle_diff_full_file },
    { category = "Diff", label = "Hide / show whitespace changes", run = M.toggle_diff_whitespace },
    { category = "Diff", label = "Toggle skipping moved code on ]c / [c", run = M.toggle_skip_moved },

    {
      category = "Diff",
      label = "Blast radius: callers of changed functions this PR missed",
      run = function()
        require("review_mode.blast_radius").run()
      end,
    },
    -- Review --
    { category = "Review", label = "Pending review", run = M.open_pending },
    {
      category = "Review",
      label = "Submit review",
      run = function()
        vim.ui.select({ "comment", "approve", "request_changes" }, { prompt = "Submit review as" }, function(kind)
          if kind then
            require("review_mode.review_buffer").submit(kind)
          end
        end)
      end,
    }, -- PR --
    { category = "PR", label = "Open in browser", run = M.open_browser },
    { category = "PR", label = "Copy PR URL", run = M.copy_url },
    { category = "PR", label = "Show PR status", run = M.status },
    { category = "PR", label = "Show PR checks", run = M.checks },
    { category = "PR", label = "Re-request review from past reviewers", run = M.rerequest_review },
    {
      category = "PR",
      label = "Toggle CI diagnostics",
      run = function()
        require("review_mode.diagnostics").toggle_ci()
      end,
    },
    {
      category = "PR",
      label = "Review a PR without checking it out",
      run = function()
        vim.ui.input({ prompt = "PR number or URL: " }, function(target)
          if target and target ~= "" then
            M.review_pr({ pr = target })
          end
        end)
      end,
    },
    {
      category = "PR",
      label = "Review inbox (PRs waiting on you)",
      run = function()
        M.inbox()
      end,
    },
    {
      category = "PR",
      label = "Remove clean review worktrees",
      run = function()
        M.checkout_clean(nil)
      end,
    },
    {
      category = "Local",
      label = "Review local changes",
      run = function()
        M.review_local({})
      end,
    },
    {
      category = "Local",
      label = "Local comments buffer",
      run = function()
        require("review_mode.local_buffer").open()
      end,
    }, -- Session --
    { category = "Session", label = "Step out of review mode", run = M.leave },
    { category = "Session", label = "Refresh the review", run = M.refresh },
    { category = "Session", label = "End the review", run = M.stop },
    -- Summary stays last: scripts/fixture.lua selects the last action
    { category = "PR", label = "Summary", run = M.summary },
  }

  -- the key bound to each action, found by the function it runs
  local keys = {}
  for _, layer in ipairs({ "session", "mode" }) do
    for lhs, value in pairs(state.config[layer].keys or {}) do
      local action = value and session_key_spec(value)
      local fn = type(action) == "string" and M[action] or action
      if type(fn) == "function" and (not keys[fn] or #lhs < #keys[fn]) then
        keys[fn] = lhs
      end
    end
  end
  for _, item in ipairs(items) do
    item.key = keys[item.run]
  end
  return items
end

-- Local reviews -------------------------------------------------------------------

--- Review two local refs, with no PR and no network. `args` is what
--- :ReviewModeLocal was given: {}, { base }, { base, head } or { "base..head" }.
function M.review_local(args)
  return M.start({ provider = "local", local_args = args or {} })
end

-- End local reviews -----------------------------------------------------------------

-- Checkout ----------------------------------------------------------------------

--- Review a PR in its own detached worktree and tabpage, leaving the current
--- checkout alone. callback(ok, err_or_result).
function M.review_pr(opts, callback)
  checkout.prepare(opts, function(result, err)
    if not result then
      vim.notify("Review Mode checkout: " .. tostring(err), vim.log.levels.ERROR)
      if callback then
        callback(false, err)
      end
      return
    end

    -- start ends a running session itself, the way :ReviewModeStop does
    M.start({
      root = result.path,
      repo = result.repo,
      pr = result.pr,
      base = result.base,
      base_ref = result.base_ref,
      head = result.head,
      workspace = "tab",
    })
    if callback then
      callback(true, result)
    end
  end)
end

M.checkout_clean = checkout.clean

--- Pick an open PR waiting on your review and review it without checking it
--- out. scope: "requested" (default), "mine" or "all".
function M.inbox(scope)
  return require("review_mode.inbox").open(scope)
end

function M.config()
  return state.config
end

function M.register_provider(name, provider)
  require("review_mode.scm").register(name, provider)
end

function M.scm_config(root)
  root = root or util.repo_root() or vim.uv.cwd()
  local config = providers.project_config(root)
  config.provider = config.provider or providers.select(root)
  if config.provider == "github" then
    return config, { command = "gh" }
  end
  if config.provider == "gitlab" then
    return config, { command = "glab" }
  end
  if config.provider == "local" then
    return config, { command = "git" }
  end
  return require("review_mode.scm").resolve(config, root)
end

function M.setup(opts)
  -- plugin/review-mode.lua skips its own argument-less setup() once this is set
  vim.g.loaded_review_mode = 1
  state.config = core.normalize_config(opts)

  if state.config.commands then
    vim.api.nvim_create_user_command("ReviewMode", function(command)
      M.toggle(command.fargs[1])
    end, {
      nargs = "?",
      desc = "Toggle Review Mode, or :ReviewMode pr:123 / repo#123 / a PR URL to name the pull request",
    })
    vim.api.nvim_create_user_command("ReviewModeEnter", M.enter, { desc = "Step into Review Mode" })
    vim.api.nvim_create_user_command(
      "ReviewModeLeave",
      M.leave,
      { desc = "Step out of Review Mode, keeping the session" }
    )
    vim.api.nvim_create_user_command("ReviewModeActions", M.actions, { desc = "Open Review Mode action picker" })
    vim.api.nvim_create_user_command("ReviewModeBrowser", M.open_browser, { desc = "Open the current PR in a browser" })
    vim.api.nvim_create_user_command("ReviewModeCopyUrl", M.copy_url, { desc = "Copy the current PR URL" })
    vim.api.nvim_create_user_command("ReviewModeChecks", M.checks, { desc = "Show current PR checks" })
    vim.api.nvim_create_user_command("ReviewModeStatus", M.status, { desc = "Show current PR status" })
    vim.api.nvim_create_user_command("ReviewModeLocal", function(command)
      M.review_local(command.fargs)
    end, { nargs = "*", desc = "Review local refs: :ReviewModeLocal [<base>] [<head>]" })
    vim.api.nvim_create_user_command("ReviewModeLocalComments", function()
      require("review_mode.local_buffer").open()
    end, { desc = "Open the local comments buffer" })
    vim.api.nvim_create_user_command("ReviewModeStop", M.stop, { desc = "Stop normal Review Mode" })
    vim.api.nvim_create_user_command("ReviewModeRefresh", M.refresh, { desc = "Refresh normal Review Mode" })
    vim.api.nvim_create_user_command("ReviewModeNextChange", M.next_change, { desc = "Alias for ReviewModeNextHunk" })
    vim.api.nvim_create_user_command("ReviewModePrevChange", M.prev_change, { desc = "Alias for ReviewModePrevHunk" })
    vim.api.nvim_create_user_command(
      "ReviewModeNextHunk",
      M.next_hunk,
      { desc = "Jump to next PR hunk in normal review mode" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModePrevHunk",
      M.prev_hunk,
      { desc = "Jump to previous PR hunk in normal review mode" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeNextComment",
      M.next_comment,
      { desc = "Jump to next PR comment in normal review mode" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModePrevComment",
      M.prev_comment,
      { desc = "Jump to previous PR comment in normal review mode" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeNextUnresolved",
      M.next_unresolved,
      { desc = "Jump to the next unresolved PR thread, across files" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModePrevUnresolved",
      M.prev_unresolved,
      { desc = "Jump to the previous unresolved PR thread, across files" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeRerequest",
      M.rerequest_review,
      { desc = "Re-request review from everyone who has reviewed the PR" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeNextFile",
      M.next_file,
      { desc = "Jump to next changed PR file in normal review mode" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModePrevFile",
      M.prev_file,
      { desc = "Jump to previous changed PR file in normal review mode" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeOldToggle",
      M.old_toggle,
      { desc = "Toggle old PR base version beside current file" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeDiffLayoutToggle",
      M.toggle_diff_layout,
      { desc = "Toggle PR diff layout between side-by-side and unified" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeDiffFullToggle",
      M.toggle_diff_full_file,
      { desc = "Toggle PR diff context between condensed and full file" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeDiffWhitespaceToggle",
      M.toggle_diff_whitespace,
      { desc = "Hide or show whitespace-only changes in PR diffs and hunks" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeThread",
      panel.show_thread,
      { desc = "Show PR comments for the current line" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModePanel",
      panel.toggle_panel,
      { desc = "Toggle the PR thread panel beside the current file" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeApplySuggestion",
      panel.apply_suggestion,
      { desc = "Apply the suggestion on the current line to the buffer" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeCompose",
      panel.compose_comment,
      { range = true, desc = "Draft a PR comment for the current line or visual range" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeReply",
      panel.reply,
      { desc = "Reply to PR comment thread on the current line" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeResolveThread",
      -- wrapped: a bare M.resolve_thread would take the command table as its
      -- thread id and never look at the current line
      function()
        M.resolve_thread()
      end,
      { desc = "Resolve PR comment thread on the current line" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeUnresolveThread",
      -- wrapped: a bare M.unresolve_thread would take the command table as its
      -- thread id and never look at the current line
      function()
        M.unresolve_thread()
      end,
      { desc = "Unresolve PR comment thread on the current line" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeComment",
      M.comment,
      { range = true, desc = "Create PR comment for current line or visual range" }
    )
    vim.api.nvim_create_user_command("ReviewModeSuggestEdits", function(command)
      M.suggest_edits({ all = command.bang })
    end, {
      bang = true,
      desc = "Queue your edits in this file (! for every PR file) as pending suggestions, and undo them",
    })
    vim.api.nvim_create_user_command(
      "ReviewModeSuggest",
      M.suggest,
      { range = true, desc = "Create PR suggestion for current line or visual range" }
    )
    vim.api.nvim_create_user_command("ReviewModeViewedToggle", function()
      M.toggle_viewed()
    end, { desc = "Toggle viewed state for the current PR file" })
    vim.api.nvim_create_user_command(
      "ReviewModeHunkViewedToggle",
      M.toggle_hunk_viewed,
      { desc = "Toggle viewed state for the PR hunk under the cursor" }
    )
    vim.api.nvim_create_user_command("ReviewModeViewedList", function(command)
      picker.list_viewed(command.args ~= "" and command.args or "all")
    end, {
      nargs = "?",
      complete = function()
        return { "all", "viewed", "unviewed" }
      end,
      desc = "Open PR file picker by viewed state",
    })
    vim.api.nvim_create_user_command("ReviewModeGrep", function(command)
      picker.grep(command.args ~= "" and command.args or "all")
    end, {
      nargs = "?",
      complete = function()
        return vim.deepcopy(api.file_filters)
      end,
      desc = "Grep the changed PR files",
    })
    vim.api.nvim_create_user_command("ReviewModeTreeFilter", function(command)
      M.tree_filter(command.args)
    end, {
      nargs = "?",
      complete = function()
        return vim.list_extend({ "off" }, api.file_filters)
      end,
      desc = "Narrow nvim-tree to the changed PR files",
    })
    vim.api.nvim_create_user_command(
      "ReviewModeViewedNext",
      M.mark_viewed_next,
      { desc = "Mark current PR file viewed and jump to next unviewed file" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeViewedFeatureToggle",
      M.toggle_viewed_feature,
      { desc = "Toggle PR viewed state" }
    )
    vim.api.nvim_create_user_command("ReviewModeCommentsToggle", M.toggle_comments, { desc = "Toggle PR comments" })
    vim.api.nvim_create_user_command(
      "ReviewModeViewedClear",
      M.clear_viewed,
      { desc = "Clear viewed state for the current PR" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeViewedSync",
      M.sync_viewed,
      { desc = "Pull viewed state from GitHub for the current PR" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeViewedSyncToggle",
      M.toggle_viewed_sync,
      { desc = "Toggle GitHub viewed-state sync" }
    )
    vim.api.nvim_create_user_command("PrViewedToggle", function()
      M.toggle_viewed()
    end, { desc = "Alias for ReviewModeViewedToggle" })
    vim.api.nvim_create_user_command("PrViewedList", function(command)
      picker.list_viewed(command.args ~= "" and command.args or "all")
    end, {
      nargs = "?",
      complete = function()
        return { "all", "viewed", "unviewed" }
      end,
      desc = "Alias for ReviewModeViewedList",
    })
    vim.api.nvim_create_user_command("ReviewModeSummary", M.summary, { desc = "Show Review Mode summary" })
    vim.api.nvim_create_user_command("ReviewModeCheckout", function(command)
      M.review_pr({ pr = command.args })
    end, { nargs = 1, desc = "Review a PR in its own worktree without checking it out" })
    vim.api.nvim_create_user_command("ReviewModeCheckoutClean", function(command)
      M.checkout_clean(command.args ~= "" and command.args or nil)
    end, { nargs = "?", desc = "Remove clean review worktrees" })
    vim.api.nvim_create_user_command("ReviewModeInbox", function(command)
      M.inbox(command.args)
    end, {
      nargs = "?",
      complete = function()
        return { "requested", "mine", "all" }
      end,
      desc = "Pick a PR waiting on your review",
    })
    -- Diagnostics and quickfix
    vim.api.nvim_create_user_command("ReviewModeQuickfix", function(command)
      require("review_mode.diagnostics").set_quickfix({ filter = command.args ~= "" and command.args or nil })
    end, {
      nargs = "?",
      complete = function()
        return { "unresolved", "all" }
      end,
      desc = "Fill the quickfix list with PR review threads",
    })
    vim.api.nvim_create_user_command("ReviewModeDiagnosticsToggle", function()
      require("review_mode.diagnostics").toggle()
    end, { desc = "Toggle PR review threads as diagnostics" })
    vim.api.nvim_create_user_command("ReviewModeCIToggle", function()
      require("review_mode.diagnostics").toggle_ci()
    end, { desc = "Toggle CI check-run annotations as diagnostics" })

    -- Blast radius --
    vim.api.nvim_create_user_command("ReviewModeBlastRadius", function(command)
      require("review_mode.blast_radius").run({ all = command.bang })
    end, {
      bang = true,
      desc = "Quickfix the callers of this file's changed functions that the PR did not touch (! for body changes too)",
    })
    -- Reactions --
    vim.api.nvim_create_user_command("ReviewModeReact", function(command)
      panel.react(command.args)
    end, {
      nargs = "?",
      complete = function()
        return vim.tbl_map(function(item)
          return item.content
        end, api.reaction_contents)
      end,
      desc = "Toggle a reaction on the latest PR comment on the current line",
    })
    -- edit and delete
    vim.api.nvim_create_user_command(
      "ReviewModeEditComment",
      panel.edit_comment,
      { desc = "Edit your most recent PR comment on the current line" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeDeleteComment",
      panel.delete_comment,
      { desc = "Delete your most recent PR comment on the current line" }
    )
    -- pending review
    vim.api.nvim_create_user_command("ReviewModePending", function()
      require("review_mode.review_buffer").open()
    end, { desc = "Open the pending review buffer" })
    vim.api.nvim_create_user_command("ReviewModeSubmit", function(command)
      if command.args == "" then
        require("review_mode.review_buffer").open()
        return
      end
      require("review_mode.review_buffer").submit(command.args)
    end, {
      nargs = "?",
      complete = function()
        return { "comment", "approve", "request_changes" }
      end,
      desc = "Submit the pending review",
    })
    -- suggestions
    vim.api.nvim_create_user_command("ReviewModeSuggestionPreview", function(command)
      panel.preview_suggestion(command.args)
    end, {
      nargs = "?",
      complete = function()
        return { "inline", "split" }
      end,
      desc = "Toggle a preview of the suggestion on the current line",
    })
    vim.api.nvim_create_user_command(
      "ReviewModeSuggestionAcceptAll",
      panel.accept_all_suggestions,
      { desc = "Apply every suggestion in the current file, after a confirmation" }
    )
    vim.api.nvim_create_user_command("ReviewModeSuggestionRevert", function(command)
      panel.revert_suggestion(command.args)
    end, { nargs = "?", desc = "Revert a trial suggestion: the one under the cursor, or one by id" })
    vim.api.nvim_create_user_command(
      "ReviewModeSuggestionList",
      panel.list_trials,
      { desc = "List the trial suggestions applied but not saved" }
    )
    vim.api.nvim_create_user_command(
      "ReviewModeSuggestionCommit",
      panel.commit_suggestions,
      { desc = "Commit the trial suggestions, crediting their authors, after a confirmation" }
    )
    -- end suggestions
  end

  if setup_done then
    return
  end

  setup_done = true

  -- Diagnostics and quickfix: requiring it wires its event subscriptions.
  require("review_mode.diagnostics").setup()
  -- Author mode: requiring it subscribes to head_moved.
  require("review_mode.author")

  vim.api.nvim_create_autocmd({ "BufReadPost", "BufEnter" }, {
    group = vim.api.nvim_create_augroup("normal_review_mode", { clear = true }),
    callback = function(args)
      diff.close_stale_side_by_side_pair()
      annotate_buffer(args.buf)
      local delay = tonumber(state.config.performance.hunk_prefetch.focused_delay_ms or 0) or 0
      if delay > 0 then
        vim.defer_fn(function()
          prefetch_current_buffer(args.buf)
        end, delay)
      else
        prefetch_current_buffer(args.buf)
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "FocusGained", "BufEnter", "TermLeave" }, {
    group = vim.api.nvim_create_augroup("normal_review_mode_head", { clear = true }),
    callback = head_watch.check,
  })

  vim.api.nvim_create_autocmd({ "CursorMoved", "BufEnter" }, {
    group = vim.api.nvim_create_augroup("normal_review_mode_panel", { clear = true }),
    callback = function()
      -- Only movement in the code window changes what the panel should show;
      -- scrolling the panel itself must not redraw it under the cursor.
      if
        state.config.panel.follow_cursor
        and panel.panel_is_open()
        and vim.api.nvim_get_current_win() ~= panel.panel_win()
      then
        panel.schedule_refresh()
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
    group = vim.api.nvim_create_augroup("normal_review_mode_old_view", { clear = true }),
    callback = function(args)
      diff.close_side_by_side_pair_for_buffer(args.buf)
    end,
  })

  vim.api.nvim_create_autocmd("WinClosed", {
    group = vim.api.nvim_create_augroup("normal_review_mode_old_view_window", { clear = true }),
    callback = function(args)
      diff.close_side_by_side_pair_for_window(tonumber(args.match))
    end,
  })

  vim.api.nvim_create_autocmd({ "WinClosed", "TabClosed" }, {
    group = vim.api.nvim_create_augroup("normal_review_mode_workspace", { clear = true }),
    callback = function()
      -- windows and tabs are mid-teardown when these fire; count them settled
      vim.schedule(maybe_stop_workspace)
    end,
  })

  vim.api.nvim_create_autocmd("QuitPre", {
    group = vim.api.nvim_create_augroup("normal_review_mode_quit", { clear = true }),
    callback = confirm_workspace_quit,
  })

  vim.api.nvim_create_autocmd("User", {
    pattern = "GitSignsUpdate",
    group = vim.api.nvim_create_augroup("normal_review_mode_gitsigns", { clear = true }),
    callback = function(args)
      local bufnr = args.data and args.data.buffer
      local path = bufnr and buf_relpath(bufnr)
      if state.active and state.maps_loaded and path and state.files[path] then
        finish_hunks_from_gitsigns(path, bufnr)
      end
    end,
  })
end

return M
