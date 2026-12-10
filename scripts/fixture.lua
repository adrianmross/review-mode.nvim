local harness = dofile(
  assert(os.getenv("REVIEW_MODE_PLUGIN_ROOT"), "REVIEW_MODE_PLUGIN_ROOT is required") .. "/scripts/lib/prelude.lua"
)

local comment_sign = ""

local wait_for = harness.wait_for

local function comment_marks()
  local ns = vim.api.nvim_get_namespaces().review_mode_normal
  if not ns then
    return {}
  end
  return vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })
end

local function diff_marks(bufnr)
  local ns = vim.api.nvim_get_namespaces().review_mode_diff
  if not ns then
    return {}
  end
  return vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })
end

local function has_icon(icons, icon)
  for _, item in ipairs(icons or {}) do
    if item.str == icon then
      return true
    end
  end
  return false
end

local function has_icon_hl(icons, icon, hl)
  for _, item in ipairs(icons or {}) do
    if item.str == icon and vim.tbl_contains(item.hl or {}, hl) then
      return true
    end
  end
  return false
end

local function has_value(values, value)
  for _, item in ipairs(values or {}) do
    if item == value then
      return true
    end
  end
  return false
end

local function has_line(lines, needle)
  for _, line in ipairs(lines or {}) do
    if line:find(needle, 1, true) then
      return true
    end
  end
  return false
end

local function has_line_parts(lines, parts)
  for _, line in ipairs(lines or {}) do
    local matched = true
    for _, part in ipairs(parts or {}) do
      if not line:find(part, 1, true) then
        matched = false
        break
      end
    end
    if matched then
      return true
    end
  end
  return false
end

local function win_by_filetype(filetype)
  for _, winid in ipairs(vim.api.nvim_list_wins()) do
    local bufnr = vim.api.nvim_win_get_buf(winid)
    if vim.bo[bufnr].filetype == filetype then
      return winid
    end
  end
  return nil
end

local function lines_by_filetype(filetype)
  local winid = assert(win_by_filetype(filetype), filetype .. " window missing")
  local bufnr = vim.api.nvim_win_get_buf(winid)
  return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), winid
end

local function close_win_by_filetype(filetype)
  local winid = win_by_filetype(filetype)
  if winid and vim.api.nvim_win_is_valid(winid) then
    vim.api.nvim_win_close(winid, true)
  end
end

local function line_number(lines, needle)
  for index, line in ipairs(lines or {}) do
    if line == needle then
      return index
    end
  end
  return nil
end

local function buffer_lines_matching(pattern)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    if name:find(pattern, 1) then
      return vim.api.nvim_buf_get_lines(buf, 0, -1, false), buf
    end
  end
  return nil, nil
end

local notifications = {}
local original_notify = vim.notify
vim.notify = function(message, level, opts)
  notifications[#notifications + 1] = tostring(message)
  return original_notify(message, level, opts)
end

local function last_notification()
  return notifications[#notifications] or ""
end

-- The real vim.ui.select reads EOF under "nvim -l" and ends the script with
-- status 0, so an unstubbed call silently skips the rest of this suite instead
-- of failing it. Every intentional picker call installs its own stub.
vim.ui.select = function()
  error("unexpected vim.ui.select call")
end

local function notification_count(needle)
  local count = 0
  for _, message in ipairs(notifications) do
    if message:find(needle, 1, true) then
      count = count + 1
    end
  end
  return count
end

local function viewed_sync_queue_count()
  -- read from disk, not state, so the count is the persisted queue itself
  local path = vim.fs.joinpath(vim.fn.stdpath("state"), "review-mode-state.db")
  if not vim.uv.fs_stat(path) then
    return 0
  end
  local out = vim.fn.system({
    "sqlite3",
    "-batch",
    "-cmd",
    ".timeout 5000",
    path,
    "SELECT count(*) FROM marks WHERE kind = 'queue';",
  })
  return tonumber(vim.trim(out)) or 0
end

local pr = require("review_mode")
local api = require("review_mode.api")
pr.setup({
  gitsigns = { enabled = false },
  nvim_tree = { enabled = false, show_viewed = true },
  -- end-of-line summaries are opt-in; this fixture covers them explicitly
  comments = { enabled = true, virtual_text = true },
  viewed = { enabled = true, sync = true },
  auto_open_first_change = false,
})

assert(pr.config().viewed.enabled, "viewed config was not enabled")
assert(pr.config().viewed.sync, "viewed sync config was not enabled")
assert(pr.config().processing == nil, "old viewed config alias should not be exposed")
assert(pr.config().comments.sign_text == comment_sign, "comment sign default was wrong")
assert(pr.config().nvim_tree.show_viewed, "show_viewed config was not enabled")
assert(pr.config().nvim_tree.show_processing == nil, "old nvim-tree viewed option alias should not be exposed")
assert(pr.config().picker.provider == "auto", "picker provider default was wrong")

local commands = vim.api.nvim_get_commands({})
assert(commands.ReviewMode, "ReviewMode command missing")
assert(not commands.ReviewModeStart, "old start command alias should be removed")
assert(commands.ReviewModeActions, "ReviewModeActions command missing")
assert(commands.ReviewModeBrowser, "ReviewModeBrowser command missing")
assert(commands.ReviewModeCopyUrl, "ReviewModeCopyUrl command missing")
assert(commands.ReviewModeChecks, "ReviewModeChecks command missing")
assert(commands.ReviewModeStatus, "ReviewModeStatus command missing")
assert(commands.ReviewModeResolveThread, "ReviewModeResolveThread command missing")
assert(commands.ReviewModeUnresolveThread, "ReviewModeUnresolveThread command missing")
assert(commands.ReviewModeSuggest, "ReviewModeSuggest command missing")
assert(commands.ReviewModeViewedToggle, "ReviewModeViewedToggle command missing")
assert(commands.ReviewModeViewedList, "ReviewModeViewedList command missing")
assert(commands.ReviewModeViewedFeatureToggle, "ReviewModeViewedFeatureToggle command missing")
assert(commands.ReviewModeDiffLayoutToggle, "ReviewModeDiffLayoutToggle command missing")
assert(commands.ReviewModeDiffFullToggle, "ReviewModeDiffFullToggle command missing")
assert(not commands.ReviewModeProcessedToggle, "old viewed toggle command alias should be removed")
assert(not commands.ReviewModeProcessedList, "old viewed list command alias should be removed")
assert(not commands.ReviewModeProcessedClear, "old viewed clear command alias should be removed")
assert(not commands.ReviewModeProcessedSync, "old viewed sync command alias should be removed")
assert(not commands.ReviewModeProcessedSyncToggle, "old viewed sync-toggle command alias should be removed")
assert(not commands.ReviewModeProcessingToggle, "old viewed feature-toggle command alias should be removed")
assert(has_value(vim.fn.getcompletion("ReviewModeViewedList ", "cmdline"), "viewed"), "viewed list completion missing")
assert(
  has_value(vim.fn.getcompletion("ReviewModeViewedList ", "cmdline"), "unviewed"),
  "unviewed list completion missing"
)

local comment_cache_dir = vim.fs.joinpath(vim.fn.stdpath("cache"), "review-mode-comments")
local stale_cache_path = vim.fs.joinpath(comment_cache_dir, "owner_repo_999.json")
local fresh_cache_path = vim.fs.joinpath(comment_cache_dir, "owner_repo_123.json")
vim.fn.mkdir(comment_cache_dir, "p")
vim.fn.writefile({ vim.json.encode({ fetched_at = 0, grouped = {}, threads = {} }) }, stale_cache_path)
local stale_time = os.time() - 60 * 24 * 60 * 60
assert(vim.uv.fs_utime(stale_cache_path, stale_time, stale_time), "could not age the stale cache entry")

pr.start()
wait_for(function()
  return api.is_changed_file("file.txt")
end, "changed file map did not load")
wait_for(function()
  return api.is_changed_file("nested/other.txt")
end, "second changed file did not load")
wait_for(function()
  return api.is_changed_file("nested/deeper/more.txt")
end, "deep changed file did not load")
wait_for(function()
  return api.is_changed_file("new.txt")
end, "added file did not load")
wait_for(function()
  return api.is_viewed_file("file.txt")
end, "GitHub viewed state did not load")
wait_for(function()
  return api.comment_count("file.txt") == 3
end, "PR comments did not load")
wait_for(function()
  return vim.uv.fs_stat(stale_cache_path) == nil
end, "stale comment cache entry was not pruned")
assert(vim.uv.fs_stat(fresh_cache_path), "current comment cache entry was pruned")

local function fake_snacks_preview()
  -- a real buffer behind it, so the preview's highlights can be read back
  local preview = { lines = {}, ft = nil, win = { buf = vim.api.nvim_create_buf(false, true) } }
  preview.reset = function() end
  preview.set_lines = function(_, lines)
    preview.lines = lines
    vim.api.nvim_buf_set_lines(preview.win.buf, 0, -1, false, lines)
  end
  preview.highlight = function(_, opts)
    preview.ft = opts and opts.ft
  end
  return preview
end

local original_snacks = rawget(_G, "Snacks")
local snacks_actions_opts = nil
local snacks_files_opts = nil
local snacks_files_preview = nil
_G.Snacks = {
  picker = {
    pick = function(opts)
      if opts.source == "review_mode_actions" then
        snacks_actions_opts = opts
        assert(opts.items[1].text:find("Comment", 1, true), "snacks action category missing")
        assert(opts.items[1].preview.text:find("Comment (reply", 1, true), "snacks action preview missing")
        -- the bound key rides in the searchable text
        assert(opts.items[1].text:find("<leader>rr", 1, true), "snacks action text lacks its key")
      elseif opts.source == "review_mode_files" then
        snacks_files_opts = opts
        if type(opts.preview) == "function" then
          local preview = fake_snacks_preview()
          opts.preview({ item = opts.items[1], preview = preview })
          snacks_files_preview = preview
        end
      else
        error("unexpected snacks picker source: " .. tostring(opts.source))
      end
    end,
  },
}
pr.config().picker.provider = "snacks"
pr.actions()
assert(snacks_actions_opts, "snacks action picker was not used")
-- The per-file line counts load asynchronously. A row drawn before they land
-- has no counts (a zero is left blank), so wait: every file here changes lines.
wait_for(function()
  for _, entry in ipairs(api.files()) do
    if entry.added + entry.removed == 0 then
      return false
    end
  end
  return #api.files() > 0
end, "the per-file line counts never loaded")
pr.list_viewed("unviewed")
assert(snacks_files_opts, "snacks viewed picker was not used")
assert(snacks_files_opts.title:find("unviewed", 1, true), "snacks file title filter missing")
assert(snacks_files_opts.items[1].preview == nil, "snacks items should not carry eagerly built previews")
-- snacks rows are colored: added green, removed red, progress and threads accented
assert(type(snacks_files_opts.format) == "function", "snacks file rows are not formatted")
local colored = {}
for _, segment in ipairs(snacks_files_opts.format(snacks_files_opts.items[1])) do
  if segment[2] then
    colored[segment[2]] = segment[1]
  end
end
assert((colored.ReviewModePickerAdded or ""):match("^%+%d"), "added lines are not colored: " .. vim.inspect(colored))
assert(
  (colored.ReviewModePickerRemoved or ""):match("^−%d"),
  "removed lines are not colored: " .. vim.inspect(colored)
)
assert(
  colored.ReviewModePickerProgressNone == "0%",
  "an unreviewed file's share is not dimmed: " .. vim.inspect(colored)
)
assert(vim.fn.hlexists("ReviewModePickerAdded") == 1, "picker highlight groups were not defined")
assert(require("review_mode.picker")._thousands(5449) == "5,449", "line counts lack thousands separators")
assert(require("review_mode.picker")._thousands(1234567) == "1,234,567", "long counts lack separators")
-- rows abbreviate; the preview header keeps the exact figure
local short = require("review_mode.picker")._short_count
for value, text in pairs({
  [39] = "39",
  [999] = "999",
  [1234] = "1.2k",
  [1000] = "1k",
  [9960] = "10k",
  [12345] = "12k",
  [999999] = "1M",
}) do
  assert(short(value) == text, string.format("short_count(%d) = %s, want %s", value, short(value), text))
end
assert(short(1234567) == "1.2M", "a million-line count is not abbreviated: " .. short(1234567))
-- matched text carries GitHub-style qualifiers for the fuzzy query
local texts = {}
for _, entry in ipairs(snacks_files_opts.items) do
  texts[entry.item.path] = entry.text
end
assert(texts["new.txt"]:find("is:unviewed", 1, true), "rows are not searchable by is:unviewed: " .. texts["new.txt"])
assert(texts["new.txt"]:find("is:added", 1, true), "an added file lacks is:added: " .. texts["new.txt"])
local discussed
for _, entry in ipairs(snacks_files_opts.items) do
  if entry.item.unresolved > 0 then
    discussed = entry
  end
end
assert(discussed, "fixture: expected a listed file with open threads")
assert(discussed.text:find("has:comments", 1, true), "a file with threads lacks has:comments: " .. discussed.text)
assert(discussed.text:find("is:unresolved", 1, true), "a file with open threads lacks is:unresolved")
assert(not texts["new.txt"]:find("has:comments", 1, true), "a file with no threads claims has:comments")
for _, entry in ipairs(snacks_files_opts.items) do
  assert(
    vim.startswith(entry.text, entry.item.label),
    "matched text does not start with the row as drawn: " .. entry.text
  )
end
-- <C-s> cycles the order, and the title names it once it is not the default.
-- On "all": its sizes differ (file.txt is 3 lines, the rest 2), so a sort that
-- did nothing could not pass for largest-first.
local function listed_paths()
  return vim.tbl_map(function(entry)
    return entry.item.path
  end, snacks_files_opts.items)
end
pr.list_viewed("all")
local unsorted = listed_paths()
assert(snacks_files_opts.actions.cycle_sort, "the files picker has no sort action")
snacks_files_opts.actions.cycle_sort(nil)
wait_for(function()
  return snacks_files_opts.title:find("by least reviewed", 1, true) ~= nil
end, "cycling the sort did not reopen the picker by least reviewed")
-- file.txt is the one viewed file here: first in reading order, last by review
assert(unsorted[1] == "file.txt" and api.is_viewed_file("file.txt"), "fixture: expected viewed file.txt first")
local by_review = listed_paths()
assert(
  by_review[#by_review] == "file.txt",
  "least-reviewed did not move the viewed file last: " .. vim.inspect(by_review)
)
snacks_files_opts.actions.cycle_sort(nil)
wait_for(function()
  return snacks_files_opts.title:find("by largest", 1, true) ~= nil
end, "cycling the sort did not reach largest")
assert(
  listed_paths()[1] == "file.txt",
  "largest-first did not put the 3-line file first: " .. vim.inspect(listed_paths())
)
local sizes = vim.tbl_map(function(entry)
  return entry.item.added + entry.item.removed
end, snacks_files_opts.items)
for index = 2, #sizes do
  assert(sizes[index - 1] >= sizes[index], "largest-first is out of order: " .. vim.inspect(sizes))
end
for _ = 1, 3 do
  snacks_files_opts.actions.cycle_sort(nil)
  vim.wait(200)
end
wait_for(function()
  return not snacks_files_opts.title:find(" by ", 1, true)
end, "the sort did not cycle back to the reading order")
assert(vim.deep_equal(listed_paths(), unsorted), "back in reading order, the rows moved")
pr.list_viewed("unviewed")
assert(type(snacks_files_opts.preview) == "function", "snacks file preview should be built per selection")
assert(snacks_files_preview, "snacks lazy preview was not invoked")
assert(snacks_files_preview.ft == "diff", "snacks file preview filetype was wrong")
assert(has_line(snacks_files_preview.lines, snacks_files_opts.items[1].item.path), "snacks file preview path missing")
-- The diff is fetched asynchronously, so it lands a turn or more after the
-- placeholder. scripts/async_preview_fixture.lua covers that flow in detail.
wait_for(function()
  return has_line(snacks_files_preview.lines, "+feature") or has_line(snacks_files_preview.lines, "+new")
end, "snacks file preview diff missing")
-- the preview is colored: the header like the row, and the diff's lines
local painted = {}
local preview_ns = vim.api.nvim_get_namespaces().review_mode_picker
for _, mark in
  ipairs(vim.api.nvim_buf_get_extmarks(snacks_files_preview.win.buf, preview_ns, 0, -1, { details = true }))
do
  painted[mark[4].hl_group] = painted[mark[4].hl_group] or mark[2]
end
assert(painted.ReviewModePickerTitle == 0, "the preview's file name is not titled: " .. vim.inspect(painted))
assert(painted.ReviewModePickerAdded == 1, "the preview's added count is not colored: " .. vim.inspect(painted))
assert(painted.DiffAdd and painted.DiffAdd > 2, "the preview's added lines are not colored: " .. vim.inspect(painted))
assert(painted.ReviewModePickerMeta, "the preview's diff header is not dimmed: " .. vim.inspect(painted))
assert(snacks_files_preview.lines[2]:find("reviewed", 1, true), "the preview does not say how far it is reviewed")
_G.Snacks = original_snacks

local telescope_state = { maps = {} }
package.preload["telescope.finders"] = function()
  return {
    new_table = function(opts)
      local entries = {}
      for _, item in ipairs(opts.results or {}) do
        entries[#entries + 1] = opts.entry_maker(item)
      end
      return { entries = entries }
    end,
  }
end
package.preload["telescope.config"] = function()
  return { values = {
    generic_sorter = function()
      return function() end
    end,
  } }
end
package.preload["telescope.actions.state"] = function()
  return {
    get_selected_entry = function()
      return telescope_state.selected
    end,
  }
end
package.preload["telescope.actions"] = function()
  return {
    close = function()
      telescope_state.closed = true
    end,
    select_default = {
      replace = function(_, fn)
        telescope_state.select_default = fn
      end,
    },
  }
end
package.preload["telescope.previewers"] = function()
  return {
    new_buffer_previewer = function(opts)
      telescope_state.previewer = opts
      return opts
    end,
  }
end
package.preload["telescope.pickers"] = function()
  return {
    new = function(_, opts)
      telescope_state.opts = opts
      return {
        find = function()
          if opts.prompt_title == "Review Mode actions" then
            telescope_state.selected = opts.finder.entries[#opts.finder.entries]
            opts.attach_mappings(17, function() end)
            telescope_state.select_default(17)
          else
            telescope_state.selected = opts.finder.entries[1]
            if opts.previewer and opts.previewer.define_preview then
              telescope_state.preview_buf = vim.api.nvim_create_buf(false, true)
              opts.previewer.define_preview(
                { state = { bufnr = telescope_state.preview_buf } },
                telescope_state.selected
              )
            end
          end
        end,
      }
    end,
  }
end
pr.config().picker.provider = "telescope"
pr.actions()
assert(last_notification():find("Files:", 1, true), "telescope action picker did not run selected action")
pr.list_viewed("unviewed")
assert(telescope_state.opts.prompt_title:find("unviewed", 1, true), "telescope viewed picker title missing")
-- Telescope colors by byte range: each range must cover exactly its text
local telescope_entry = telescope_state.opts.finder.entries[1]
assert(type(telescope_entry.display) == "function", "telescope file rows are not colored")
local shown, ranges = telescope_entry.display(telescope_entry)
local ranged = {}
for _, range in ipairs(ranges) do
  ranged[range[2]] = shown:sub(range[1][1] + 1, range[1][2])
end
assert((ranged.ReviewModePickerAdded or ""):match("^%+%d+$"), "telescope added range is off: " .. vim.inspect(ranged))
assert(
  (ranged.ReviewModePickerRemoved or ""):match("^−%d+$"),
  "telescope removed range is off: " .. vim.inspect(ranged)
)
assert(ranged.ReviewModePickerProgressNone == "0%", "telescope progress range is off: " .. vim.inspect(ranged))
wait_for(function()
  local preview_lines = vim.api.nvim_buf_get_lines(telescope_state.preview_buf, 0, -1, false)
  return has_line(preview_lines, "+feature") or has_line(preview_lines, "+new")
end, "telescope file preview diff missing")
vim.api.nvim_buf_delete(telescope_state.preview_buf, { force = true })
for _, module in ipairs({
  "telescope.finders",
  "telescope.config",
  "telescope.actions.state",
  "telescope.actions",
  "telescope.previewers",
  "telescope.pickers",
}) do
  package.loaded[module] = nil
  package.preload[module] = nil
end
pr.config().picker.provider = "native"

pr.copy_url()
wait_for(function()
  return last_notification():find("Copied PR URL: https://github.com/owner/repo/pull/123", 1, true) ~= nil
end, "copy URL command did not copy PR URL")
assert(vim.fn.getreg('"') == "https://github.com/owner/repo/pull/123", "copy URL register was wrong")

pr.status()
wait_for(function()
  return win_by_filetype("markdown") ~= nil
end, "status preview did not open")
local status_lines = lines_by_filetype("markdown")
assert(has_line(status_lines, "# Improve review tools"), "status title missing")
assert(has_line(status_lines, "Review: REVIEW_REQUIRED"), "status review decision missing")
close_win_by_filetype("markdown")

pr.checks()
wait_for(function()
  return win_by_filetype("text") ~= nil
end, "checks preview did not open")
local check_lines = lines_by_filetype("text")
assert(has_line(check_lines, "validate"), "checks output missing")
close_win_by_filetype("text")

vim.cmd.edit("file.txt")
vim.api.nvim_win_set_cursor(0, { 2, 0 })
pr.resolve_thread()
wait_for(function()
  return last_notification():find("Resolved PR review thread", 1, true) ~= nil
end, "resolve thread command did not report success")
pr.unresolve_thread()
wait_for(function()
  return last_notification():find("Unresolved PR review thread", 1, true) ~= nil
end, "unresolve thread command did not report success")

local original_confirm = vim.fn.confirm
local confirm_prompts = {}
vim.fn.confirm = function(prompt)
  confirm_prompts[#confirm_prompts + 1] = prompt
  return 1
end

vim.api.nvim_win_set_cursor(0, { 2, 0 })
pr.reply()
local composer_win = win_by_filetype("markdown")
assert(composer_win, "reply did not open a draft buffer")
vim.api.nvim_buf_set_lines(vim.api.nvim_win_get_buf(composer_win), 0, -1, false, { "looks good to me" })

-- A draft posts nothing until it is confirmed.
pr.composer_reference()
local draft_lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(composer_win), 0, -1, false)
assert(has_line(draft_lines, "`file.txt:2`"), "draft reference did not cite the source line")
assert(has_line(draft_lines, "two"), "draft reference did not quote the source line")
assert(last_notification():find("Submitted PR thread reply", 1, true) == nil, "draft posted before confirmation")

pr.composer_submit()
assert(#confirm_prompts > 0 and confirm_prompts[1]:find("Post this reply", 1, true), "reply was not confirmed first")
wait_for(function()
  return last_notification():find("Submitted PR thread reply", 1, true) ~= nil
end, "reply command did not post a thread reply")
vim.fn.confirm = original_confirm

-- :ReviewModeSuggest opens the lines as code, in a buffer with the file's
-- filetype; writing it puts them in the draft as a suggestion block
-- (headless -u NONE detects no filetype, so give the file one to carry over)
vim.bo.filetype = "text"
local source_ft = vim.bo.filetype
vim.api.nvim_win_set_cursor(0, { 2, 0 })
pr.suggest()
local function code_win()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)):find("review%-mode://suggestion%-code") then
      return win, vim.api.nvim_win_get_buf(win)
    end
  end
end
local scratch_win, scratch_buf = code_win()
assert(scratch_win, "suggest did not open the lines as code")
assert(vim.bo[scratch_buf].filetype == source_ft, "the code buffer should take the file's filetype")
assert(vim.api.nvim_buf_get_lines(scratch_buf, 0, -1, false)[1] == "two", "the code buffer should start from the line")
vim.api.nvim_buf_set_lines(scratch_buf, 0, -1, false, { "two improved" })
vim.api.nvim_set_current_win(scratch_win)
vim.cmd.write()
assert(code_win() == nil, "writing the code buffer should close it")
local suggest_win
for _, win in ipairs(vim.api.nvim_list_wins()) do
  if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)):find("review%-mode://comment") then
    suggest_win = win
  end
end
assert(suggest_win, "suggest did not open a draft")
local suggest_buf = vim.api.nvim_win_get_buf(suggest_win)
local suggest_lines = vim.api.nvim_buf_get_lines(suggest_buf, 0, -1, false)
assert(
  has_line(suggest_lines, "```suggestion") and has_line(suggest_lines, "two improved"),
  "the code was not written back"
)
-- C-g again edits that block rather than adding a second; q leaves it alone
vim.api.nvim_set_current_win(suggest_win)
pr.composer_suggest()
scratch_win, scratch_buf = code_win()
assert(vim.api.nvim_buf_get_lines(scratch_buf, 0, -1, false)[1] == "two improved", "C-g should reopen the block")
vim.api.nvim_buf_set_lines(scratch_buf, 0, -1, false, { "two better" })
vim.api.nvim_set_current_win(scratch_win)
vim.cmd.write()
suggest_lines = vim.api.nvim_buf_get_lines(suggest_buf, 0, -1, false)
assert(has_line(suggest_lines, "two better") and not has_line(suggest_lines, "two improved"), "rewrite lost")
vim.api.nvim_set_current_win(suggest_win)
pr.composer_suggest()
scratch_win, scratch_buf = code_win()
vim.api.nvim_buf_set_lines(scratch_buf, 0, -1, false, { "discarded" })
vim.api.nvim_set_current_win(scratch_win)
vim.cmd("normal q")
suggest_lines = vim.api.nvim_buf_get_lines(suggest_buf, 0, -1, false)
assert(not has_line(suggest_lines, "discarded"), "q should leave the draft unchanged")
local fences = 0
for _, line in ipairs(suggest_lines) do
  fences = fences + (line == "```suggestion" and 1 or 0)
end
assert(fences == 1, "the draft should hold one suggestion block, got " .. fences)
vim.fn.confirm = function()
  return 1
end
pr.composer_submit()
vim.fn.confirm = original_confirm
wait_for(function()
  return last_notification():find("Submitted PR comment on file.txt:2", 1, true) ~= nil
end, "suggest command did not create a PR comment")
-- the posted comment is shown until the reload replaces the list; count after it
wait_for(function()
  return not api.unstable_state().comments_loading
end, "reload after the suggest comment did not finish")

pr.summary()
assert(last_notification():find("Files: 1 viewed, 3 unviewed, 4 total", 1, true), "summary file counts were wrong")
assert(last_notification():find("Comments: 4", 1, true), "summary comment count was wrong")
assert(
  last_notification():find("Threads: 3 total, 1 resolved, 2 unresolved", 1, true),
  "summary thread counts were wrong: " .. last_notification()
)

vim.cmd.edit("file.txt")
wait_for(function()
  local marks = comment_marks()
  local details = marks[1] and marks[1][4] or {}
  local virt_text = details.virt_text or {}
  return #marks == 2
    and vim.trim(details.sign_text or "") == comment_sign
    and details.number_hl_group == nil
    and virt_text[1]
    and virt_text[1][1] == "\t"
    and virt_text[2]
    and virt_text[2][1] == "■"
end, "comment sign was not placed")

vim.api.nvim_win_set_cursor(0, { 1, 0 })
pr.next_comment()
assert(vim.api.nvim_win_get_cursor(0)[1] == 2, "next comment did not jump to first comment")
pr.next_comment()
assert(vim.api.nvim_win_get_cursor(0)[1] == 4, "next comment did not jump to second comment")
pr.prev_comment()
assert(vim.api.nvim_win_get_cursor(0)[1] == 2, "previous comment did not jump back")

pr.show_thread()
wait_for(function()
  return win_by_filetype("review-thread") ~= nil
end, "thread preview did not open")
local thread_lines = lines_by_filetype("review-thread")
assert(has_line(thread_lines, "reviewer"), "thread preview author missing")
assert(has_line(thread_lines, "owner"), "thread preview author association missing")
assert(has_line(thread_lines, "Needs review"), "thread preview body missing")
assert(has_line(thread_lines, "file.txt:2"), "thread preview location missing")
assert(has_line(thread_lines, "open"), "thread preview resolution state missing")
assert(has_line(thread_lines, "👍 2"), "thread preview reactions missing")
assert(has_line(thread_lines, "┌ suggestion"), "thread preview suggestion block missing")
assert(has_line(thread_lines, "│-two"), "thread preview suggestion did not show the replaced line")
assert(has_line(thread_lines, "│+two improved"), "thread preview suggestion did not show the new line")
assert(not has_line(thread_lines, "```"), "thread preview leaked a raw markdown fence")
close_win_by_filetype("review-thread")

-- A resolved thread with a reply renders both comments and the reply badge.
vim.api.nvim_win_set_cursor(0, { 4, 0 })
pr.show_thread()
wait_for(function()
  return win_by_filetype("review-thread") ~= nil
end, "resolved thread preview did not open")
local resolved_lines = lines_by_filetype("review-thread")
assert(has_line(resolved_lines, "Check final line"), "resolved thread first comment missing")
assert(has_line(resolved_lines, "Fixed in the follow-up commit."), "resolved thread reply missing")
assert(has_line(resolved_lines, "↳ maintainer"), "resolved thread reply author missing")
assert(has_line(resolved_lines, "resolved"), "resolved thread state missing")
assert(has_line(resolved_lines, "↩ 1"), "resolved thread reply count missing")
close_win_by_filetype("review-thread")
vim.api.nvim_win_set_cursor(0, { 2, 0 })

-- Panel ---------------------------------------------------------------------
-- The public API has to be enough to build a UI on: read the session, list
-- files and threads, render them, subscribe, and write back.
local session = api.session()
assert(session and session.repo == "owner/repo" and session.pr == "123", "api.session did not describe the session")
assert(session.root and session.base == "main", "api.session missing root/base")
assert(api.is_active(), "api.is_active was false during a session")

local api_files = api.files()
assert(#api_files == 4, "api.files returned the wrong file count")
local by_path = {}
for _, entry in ipairs(api_files) do
  by_path[entry.path] = entry
end
assert(by_path["file.txt"], "api.files missed file.txt")
assert(by_path["file.txt"].added == 2 and by_path["file.txt"].removed == 1, "api.files stats were wrong")
assert(by_path["file.txt"].comments == 3, "api.files comment count was wrong")
assert(by_path["file.txt"].unresolved == 1, "api.files unresolved count was wrong")
assert(api.file("nope.txt") == nil, "api.file returned an entry for an unchanged path")

local all_threads = api.threads({})
assert(#all_threads >= 2, "api.threads returned too few threads")
local line_threads = api.threads({ path = "file.txt", line = 2 })
assert(#line_threads == 1, "api.threads did not filter by line")
assert(line_threads[1].comments[1].author == "reviewer", "api.threads lost the comment author")
local resolved_hidden = api.threads({ path = "file.txt" })
local with_resolved = api.threads({ path = "file.txt", include_resolved = true })
assert(#with_resolved > #resolved_hidden, "api.threads ignored include_resolved")

local api_lines, api_marks = api.render_threads(line_threads, { width = 60 })
assert(has_line(api_lines, "Needs review"), "api.render_threads produced no body")
assert(#api_marks > 0, "api.render_threads produced no highlights")
assert(api.suggestion(line_threads[1].comments[1]), "api.suggestion did not find the suggestion block")

local seen = 0
local unsubscribe = api.on("viewed_changed", function()
  seen = seen + 1
end)
assert(api.set_viewed("new.txt", true), "api.set_viewed failed")
assert(api.is_viewed_file("new.txt"), "api.set_viewed did not mark the file viewed")
assert(api.set_viewed("new.txt", false), "api.set_viewed could not unmark")
assert(not api.is_viewed_file("new.txt"), "api.set_viewed did not unmark the file")
unsubscribe()
local after_unsub = seen
api.set_viewed("new.txt", true)
assert(seen == after_unsub, "api.on unsubscribe did not stop the subscription")
api.set_viewed("new.txt", false)

-- hooks: an override decides where the panel goes, observers see the events
local hook_events = {}
local hook_window_calls = 0
pr.config().hooks = {
  on_panel_open = function(ctx)
    hook_events[#hook_events + 1] = { "panel_open", ctx }
  end,
  on_panel_close = function()
    hook_events[#hook_events + 1] = { "panel_close" }
  end,
  on_comment_posted = function(ctx)
    hook_events[#hook_events + 1] = { "comment_posted", ctx }
  end,
  open_panel_window = function(ctx)
    hook_window_calls = hook_window_calls + 1
    vim.cmd("topleft vsplit")
    vim.api.nvim_win_set_width(0, 40)
    assert(ctx.buf and vim.api.nvim_buf_is_valid(ctx.buf), "panel hook got no buffer")
    return vim.api.nvim_get_current_win()
  end,
}

pr.toggle_panel()
assert(pr.panel_is_open(), "panel did not open")
assert(hook_window_calls == 1, "open_panel_window hook was not used")
assert(vim.api.nvim_win_get_width(pr.panel_win()) == 40, "panel hook window width was ignored")
assert(hook_events[1] and hook_events[1][1] == "panel_open", "on_panel_open did not fire")
wait_for(function()
  return has_line(lines_by_filetype("review-thread"), "Needs review")
end, "panel did not render the thread on the cursor line")
local panel_lines, panel_win = lines_by_filetype("review-thread")
assert(vim.wo[panel_win].winbar:find("r reply", 1, true), "panel keys missing: " .. vim.wo[panel_win].winbar)
-- the winbar lists only what acts here: someone else's suggestion
local bar = vim.wo[panel_win].winbar
assert(bar:find("gp preview", 1, true) and bar:find("a apply", 1, true), "keys for a suggestion missing: " .. bar)
assert(not bar:find("P post", 1, true) and not bar:find("dd delete", 1, true), "keys that cannot act here: " .. bar)
-- a bar wider than the panel drops keys from the end, never ? more
assert(vim.fn.strdisplaywidth(bar) < vim.api.nvim_win_get_width(panel_win), "keys overflow the panel: " .. bar)
assert(bar:sub(1, 7) == "r reply" and bar:sub(-6) == "? more", "the bar lost its first or last key: " .. bar)
-- ? lists every key in the panel, and again hides them
vim.api.nvim_feedkeys("?", "mx", false)
assert(has_line(lines_by_filetype("review-thread"), "]m [m comment"), "? did not list every key")
vim.api.nvim_feedkeys("?", "mx", false)
assert(not has_line(lines_by_filetype("review-thread"), "]m [m comment"), "? did not hide the key list")
-- y copies the link of the comment under the cursor
vim.fn.setreg('"', "")
vim.api.nvim_win_set_cursor(panel_win, { 2, 0 })
vim.api.nvim_feedkeys("y", "mx", false)
assert(
  vim.fn.getreg('"') == "https://github.com/owner/repo/pull/123#discussion_r1",
  "y did not copy the comment link: " .. vim.fn.getreg('"')
)
-- on a line with a thread, <leader>rt goes into it; back to the code for the rest
assert(vim.api.nvim_get_current_win() == panel_win, "toggle_panel did not focus the thread on the line")
vim.cmd.wincmd("p")
assert(vim.api.nvim_get_current_win() ~= panel_win, "wincmd p did not leave the panel")
assert(has_line(panel_lines, "│+two improved"), "panel suggestion diff missing")

local panel_ns = vim.api.nvim_get_namespaces().review_mode_panel
assert(panel_ns, "panel highlight namespace missing")
local panel_groups = {}
for _, mark in
  ipairs(vim.api.nvim_buf_get_extmarks(vim.api.nvim_win_get_buf(panel_win), panel_ns, 0, -1, { details = true }))
do
  panel_groups[mark[4].hl_group or mark[4].line_hl_group or ""] = true
end
assert(panel_groups.ReviewModeSuggestionAdd, "panel did not highlight the suggested lines")
assert(panel_groups.ReviewModeSuggestionDelete, "panel did not highlight the replaced lines")
assert(panel_groups.ReviewModeCommentAuthor, "panel did not highlight the comment author")
assert(panel_groups.ReviewModeUnresolved, "panel did not highlight the unresolved state")

-- Applying a suggestion edits the buffer and leaves it unsaved.
vim.cmd.edit("file.txt")
vim.api.nvim_win_set_cursor(0, { 2, 0 })
pr.apply_suggestion()
assert(vim.api.nvim_buf_get_lines(0, 1, 2, false)[1] == "two improved", "suggestion was not applied to the buffer")
vim.cmd("silent undo")
assert(vim.api.nvim_buf_get_lines(0, 1, 2, false)[1] == "two", "undo did not restore the buffer")
vim.bo.modified = false

-- the panel must still follow the real file while a side-by-side diff is open
pr.old_toggle()
wait_for(function()
  return #vim.api.nvim_list_wins() >= 3
end, "side-by-side diff did not open beside the panel")
local diff_wins = api.diff_windows()
assert(#diff_wins == 1, "diff_windows should report only the base buffer window")
wait_for(function()
  return has_line(lines_by_filetype("review-thread"), "Needs review")
end, "panel lost the code window while a side-by-side diff was open")
pr.old_toggle()
wait_for(function()
  return #api.diff_windows() == 0
end, "diff_windows still reported a window after the diff closed")

-- from the code on a thread's line the first press goes into the panel; the
-- second, from inside it, closes it
pr.toggle_panel()
assert(pr.panel_is_open() and vim.api.nvim_get_current_win() == pr.panel_win(), "toggle did not go into the panel")
pr.toggle_panel()
assert(not pr.panel_is_open(), "panel did not close")
assert(hook_events[#hook_events][1] == "panel_close", "on_panel_close did not fire")

-- a hook that throws must be reported, not fatal
pr.config().hooks = {
  on_panel_open = function()
    error("boom")
  end,
}
pr.toggle_panel()
assert(pr.panel_is_open(), "a failing hook stopped the panel from opening")
assert(last_notification():find("failed", 1, true), "a failing hook was not reported")
pr.toggle_panel()
pr.config().hooks = {}

-- Drafting a comment seeds a suggestion from the lines it targets.
vim.api.nvim_win_set_cursor(0, { 2, 0 })
pr.compose_comment()
local draft_win = assert(win_by_filetype("markdown"), "compose_comment did not open a draft buffer")
pr.composer_suggest()
-- the lines open as code first; writing them seeds the block
vim.cmd.write()
assert(
  has_line(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(draft_win), 0, -1, false), "```suggestion"),
  "draft suggestion block missing"
)
vim.fn.confirm = function()
  return 1
end
pr.composer_cancel()
vim.fn.confirm = original_confirm
assert(not win_by_filetype("markdown"), "draft buffer stayed open after cancel")

pr.toggle_viewed()
assert(not api.is_viewed_file("file.txt"), "viewed toggle did not mark file unviewed")

local native_select = nil
local original_select = vim.ui.select
vim.ui.select = function(items, opts, callback)
  native_select = { items = items, opts = opts, callback = callback }
end
pr.list_viewed("unviewed")
vim.ui.select = original_select
assert(native_select, "native viewed picker did not use vim.ui.select")
assert(native_select.opts.prompt:find("unviewed", 1, true), "native picker prompt filter missing")
local native_labels = vim.tbl_map(function(item)
  return native_select.opts.format_item(item)
end, native_select.items)
assert(
  -- reviewed share, lines, every thread with how many are resolved, path
  has_line_parts(native_labels, { "0%", "+2 −1", comment_sign .. " 2 ✓1", "file.txt" }),
  "native picker file label was wrong"
)
assert(
  has_line_parts(native_labels, { "0%", "+1 −1", comment_sign .. " 1", "nested/other.txt" }),
  "native picker nested file label was wrong"
)
assert(
  has_line_parts(native_labels, { "0%", "+1 −1", "nested/deeper/more.txt" }),
  "native picker deep file label was wrong"
)
assert(has_line_parts(native_labels, { "0%", "+2", "new.txt" }), "native picker added file label was wrong")
-- a zero is left blank, and the columns are only as wide as this PR needs
for _, label in ipairs(native_labels) do
  assert(not label:find("−0", 1, true), "a zero count was printed: " .. label)
  -- the counts sit together, as in a diffstat, and the progress column is no
  -- wider than "0%" plus one space of padding
  assert(not label:find("−", 1, true) or label:find("%+%d+ −%d"), "added and removed are split apart: " .. label)
  assert(label:find("^%s?%S+%s%s[%+%S]"), "the progress column is wider than it needs: " .. label)
end
-- the title carries the whole review
assert(
  -- short enough for a border; the full totals live in the statusline and summary
  native_select.opts.prompt == "Files [unviewed] · 0% · 4 left",
  "native picker title is not the short totals: " .. native_select.opts.prompt
)
-- overall progress weighs files by changed lines: new.txt is 2 of the 9, so
-- viewing only it reads 22%, not the 25% a per-file count would give. The flag
-- is set directly so no viewed sync is queued for the tests further down.
local session = api.unstable_state()
session.viewed["new.txt"] = true
assert(api.review_percent() == 22, "overall progress is not by changed lines: " .. api.review_percent())
assert(pr.statusline():find(" 22%% "), "statusline lacks the reviewed share: " .. pr.statusline())
pr.summary()
assert(last_notification():find("Reviewed: 22% of changed lines, 3 file(s) left", 1, true), last_notification())
assert(last_notification():find("Lines: +6 -3", 1, true), "summary lacks the line totals: " .. last_notification())
session.viewed["new.txt"] = nil

local selected_native_item = native_select.items[1]
native_select.callback(selected_native_item)
wait_for(function()
  return vim.api.nvim_buf_get_name(0):find(selected_native_item.path, 1, true) ~= nil
end, "native picker selection did not open the file")

native_select = nil
vim.ui.select = function(items, opts, callback)
  native_select = { items = items, opts = opts, callback = callback }
end
pr.list_viewed("viewed")
vim.ui.select = original_select
assert(not native_select, "native picker should not open without matching files")
assert(last_notification():find("no viewed PR files", 1, true), "empty native picker notification missing")

pr.config().viewed.sync = false
pr.stop()
pr.start()
wait_for(function()
  return api.is_changed_file("file.txt")
end, "changed file map did not reload")
assert(not api.is_viewed_file("file.txt"), "local unviewed state did not persist")

pr.config().viewed.sync = true
pr.sync_viewed()
wait_for(function()
  return api.is_viewed_file("file.txt")
end, "GitHub viewed sync did not restore viewed state")

vim.env.REVIEW_MODE_FAIL_MUTATION = "1"
pr.toggle_viewed()
wait_for(function()
  return viewed_sync_queue_count() == 1
end, "failed viewed sync mutation was not queued")

-- a failed flush must release the in-flight guard instead of waiting out a timer
local queued_notifications = notification_count("Review Mode viewed sync queued")
pr.flush_viewed_sync()
wait_for(function()
  return notification_count("Review Mode viewed sync queued") == queued_notifications + 1
end, "failed viewed sync flush was not reported")
pr.flush_viewed_sync()
wait_for(function()
  return notification_count("Review Mode viewed sync queued") == queued_notifications + 2
end, "failed viewed sync flush left the in-flight guard stuck")
vim.env.REVIEW_MODE_FAIL_MUTATION = nil
pr.flush_viewed_sync()
wait_for(function()
  return viewed_sync_queue_count() == 0
end, "queued viewed sync mutation was not flushed")

-- a generation bump mid-flush must not wedge every later flush
vim.env.REVIEW_MODE_FAIL_MUTATION = "1"
pr.toggle_viewed()
wait_for(function()
  return viewed_sync_queue_count() == 1
end, "second failed viewed sync mutation was not queued")
local wedged_notifications = notification_count("Review Mode viewed sync queued")
pr.flush_viewed_sync()
pr.refresh()
wait_for(function()
  return api.is_changed_file("file.txt")
end, "refresh did not reload the changed file map")
pr.flush_viewed_sync()
wait_for(function()
  return notification_count("Review Mode viewed sync queued") > wedged_notifications
end, "a refresh during a flush wedged the viewed sync queue")
vim.env.REVIEW_MODE_FAIL_MUTATION = nil
pr.flush_viewed_sync()
wait_for(function()
  return viewed_sync_queue_count() == 0
end, "queued viewed sync mutation was not flushed after a refresh")

-- a flush asked for while a failing one is in flight must run once it settles
vim.env.REVIEW_MODE_FAIL_MUTATION = "1"
pr.toggle_viewed()
wait_for(function()
  return viewed_sync_queue_count() == 1
end, "third failed viewed sync mutation was not queued")
vim.env.REVIEW_MODE_SLOW_MUTATION = "1"
pr.flush_viewed_sync()
vim.env.REVIEW_MODE_FAIL_MUTATION = nil
vim.env.REVIEW_MODE_SLOW_MUTATION = nil
pr.flush_viewed_sync()
wait_for(function()
  return viewed_sync_queue_count() == 0
end, "a flush requested mid-flight was dropped when the in-flight flush failed")

vim.cmd.edit("file.txt")
pr.mark_viewed_next()
wait_for(function()
  return vim.api.nvim_buf_get_name(0):find("nested/deeper/more%.txt$", 1) ~= nil
end, "mark viewed next did not jump to next unviewed file")

package.preload["nvim-tree.renderer.decorator"] = function()
  return {
    extend = function()
      return {}
    end,
  }
end

local Decorator = require("review_mode.integrations.nvim_tree")
local decorator = setmetatable({}, { __index = Decorator })
decorator:new()
local tree_node = { absolute_path = vim.fs.joinpath(api.root(), "file.txt") }
local icons = decorator:icons(tree_node)
assert(api.unresolved_count("file.txt") == 1, "unresolved file comment count was wrong")
assert(has_icon(icons, comment_sign .. " 1"), "nvim-tree comment marker missing")
assert(has_icon(icons, "✓"), "nvim-tree viewed marker missing")
assert(has_icon_hl(icons, "✓", "ReviewModeTreeViewed"), "nvim-tree viewed marker highlight was wrong")
assert(not has_icon(icons, "☐"), "nvim-tree changed marker shown for viewed file")
assert(decorator:highlight_group(tree_node) == "ReviewModeTreeViewed", "nvim-tree viewed file highlight was wrong")

local unviewed_tree_node = { absolute_path = vim.fs.joinpath(api.root(), "nested/other.txt") }
icons = decorator:icons(unviewed_tree_node)
assert(api.unresolved_count("nested/other.txt") == 1, "unresolved nested file comment count was wrong")
assert(has_icon(icons, comment_sign .. " 1"), "nvim-tree nested comment marker missing")
assert(api.unviewed_count("nested/other.txt") == 1, "unviewed file count was wrong")
assert(has_icon(icons, "☐ 1"), "nvim-tree changed marker missing for unviewed file")
assert(has_icon_hl(icons, "☐ 1", "ReviewModeTreeChanged"), "nvim-tree changed marker highlight was wrong")
assert(not has_icon(icons, "✓"), "nvim-tree viewed marker shown for unviewed file")
assert(
  decorator:highlight_group(unviewed_tree_node) == "ReviewModeTreeChanged",
  "nvim-tree changed file highlight was wrong"
)

local dir_node = { absolute_path = vim.fs.joinpath(api.root(), "nested") }
local dir_icons = decorator:icons(dir_node)
assert(api.unresolved_count("nested") == 1, "unresolved folder comment count was wrong")
assert(has_icon(dir_icons, comment_sign .. " 1"), "nvim-tree folder comment marker missing")
assert(api.unviewed_count("nested") == 2, "unviewed folder count was wrong")
assert(has_icon(dir_icons, "☐ 2"), "nvim-tree changed folder marker missing")
assert(has_icon_hl(dir_icons, "☐ 2", "ReviewModeTreeChanged"), "nvim-tree changed folder marker highlight was wrong")
assert(not api.is_viewed_dir("nested"), "viewed dir state was true before all children were viewed")
assert(decorator:highlight_group(dir_node) == "ReviewModeTreeChanged", "nvim-tree changed folder highlight was wrong")

dir_node.open = true
assert(decorator:icons(dir_node) == nil, "nvim-tree open folder markers should be hidden")
dir_node.open = false

local deep_dir_node = { absolute_path = vim.fs.joinpath(api.root(), "nested/deeper") }
local deep_dir_icons = decorator:icons(deep_dir_node)
assert(api.unviewed_count("nested/deeper") == 1, "unviewed deep folder count was wrong")
assert(has_icon(deep_dir_icons, "☐ 1"), "nvim-tree deep folder marker missing")

pr.mark_viewed("nested/deeper/more.txt", { silent = true })
wait_for(function()
  return api.is_viewed_dir("nested/deeper")
end, "viewed deep dir state did not cascade after child was viewed")
assert(api.unviewed_count("nested/deeper") == 0, "unviewed deep folder count did not clear after child was viewed")
assert(api.unviewed_count("nested") == 1, "unviewed parent folder count did not update after deep child was viewed")
deep_dir_icons = decorator:icons(deep_dir_node)
assert(has_icon(deep_dir_icons, "✓"), "nvim-tree viewed deep folder marker missing")
assert(
  has_icon_hl(deep_dir_icons, "✓", "ReviewModeTreeViewed"),
  "nvim-tree viewed deep folder marker highlight was wrong"
)

pr.mark_viewed("nested/other.txt", { silent = true })
wait_for(function()
  return api.is_viewed_dir("nested")
end, "viewed dir state did not cascade after all children were viewed")
assert(api.unviewed_count("nested") == 0, "unviewed folder count did not clear after children were viewed")
dir_icons = decorator:icons(dir_node)
assert(has_icon(dir_icons, comment_sign .. " 1"), "nvim-tree viewed folder comment marker missing")
assert(has_icon(dir_icons, "✓"), "nvim-tree viewed folder marker missing")
assert(has_icon_hl(dir_icons, "✓", "ReviewModeTreeViewed"), "nvim-tree viewed folder marker highlight was wrong")
assert(decorator:highlight_group(dir_node) == "ReviewModeTreeViewed", "nvim-tree viewed folder highlight was wrong")

-- a toggle must invalidate the rolled-up directory totals within the same turn
local nested_unviewed = api.unviewed_count("nested")
pr.toggle_viewed("nested/other.txt")
assert(api.unviewed_count("nested") == nested_unviewed + 1, "directory unviewed count was stale after toggle")
pr.toggle_viewed("nested/other.txt")
assert(api.unviewed_count("nested") == nested_unviewed, "directory unviewed count was stale after restoring toggle")

pr.config().nvim_tree.show_viewed = false
icons = decorator:icons(tree_node)
assert(has_icon(icons, comment_sign .. " 1"), "nvim-tree comment marker missing when viewed marker disabled")
assert(has_icon(icons, "☐"), "nvim-tree changed marker missing when viewed marker disabled")
assert(not has_icon(icons, "✓"), "nvim-tree viewed marker shown when disabled")
dir_icons = decorator:icons(dir_node)
assert(has_icon(dir_icons, comment_sign .. " 1"), "nvim-tree folder comment marker missing when viewed marker disabled")
assert(has_icon(dir_icons, "☐"), "nvim-tree changed folder marker missing when viewed marker disabled")
assert(not has_icon(dir_icons, "✓"), "nvim-tree viewed folder marker shown when disabled")
pr.config().nvim_tree.show_viewed = true

pr.config().nvim_tree.show_comments = false
icons = decorator:icons(tree_node)
assert(not has_icon(icons, comment_sign .. " 1"), "nvim-tree comment marker shown when comments disabled")
assert(has_icon(icons, "✓"), "nvim-tree viewed marker missing when comments disabled")
pr.config().nvim_tree.show_comments = true

vim.cmd.edit("file.txt")
pr.toggle_comments()
wait_for(function()
  return api.comment_count("file.txt") == 0 and #comment_marks() == 0
end, "comment toggle did not clear comment markers")
pr.toggle_comments()
wait_for(function()
  return api.comment_count("file.txt") == 3 and #comment_marks() == 2
end, "comment toggle did not restore comment markers")

pr.toggle_viewed_feature()
assert(not pr.config().viewed.enabled, "viewed feature toggle did not disable viewed tracking")
assert(not api.is_viewed_file("file.txt"), "viewed marker stayed active while viewed tracking disabled")
pr.toggle_viewed_feature()
assert(pr.config().viewed.enabled, "viewed feature toggle did not enable viewed tracking")
wait_for(function()
  return api.is_viewed_file("file.txt")
end, "viewed feature toggle did not restore viewed state")

vim.api.nvim_win_set_cursor(0, { 1, 0 })
pr.next_hunk()
wait_for(function()
  return vim.api.nvim_win_get_cursor(0)[1] == 2
end, "lazy hunk navigation failed")

local before = vim.o.diffopt
pr.old_toggle()
wait_for(function()
  return #vim.api.nvim_list_wins() == 2
end, "old split did not open")
assert(vim.o.diffopt:find("linematch:0", 1, true), "fast diffopt not applied")

local found = false
local base_lines, base_buf = buffer_lines_matching("pr%-base://")
if base_lines then
  assert(base_lines[1] == "one" and base_lines[2] == "" and base_lines[3] == "base", "base content not preserved")
  found = true
end
assert(found, "base buffer not found")
local side_by_side_span_found = false
for _, mark in ipairs(diff_marks(vim.api.nvim_get_current_buf())) do
  local _, row, col, details = unpack(mark)
  if row == 3 and col == 4 and details.end_col == #"base changed" and details.priority >= 1000 then
    side_by_side_span_found = true
  end
end
assert(side_by_side_span_found, "side-by-side partial changed span missing")

-- a removed line whose content starts with "--" must not be read as a diff header
pr.old_toggle()
wait_for(function()
  return #vim.api.nvim_list_wins() == 1
end, "side-by-side pair did not close before comment-line diff check")
vim.cmd.edit("nested/other.txt")
pr.old_toggle()
wait_for(function()
  return #vim.api.nvim_list_wins() == 2 and buffer_lines_matching("pr%-base://") ~= nil
end, "side-by-side diff did not open for comment-line change")
local comment_span_found = false
for _, mark in ipairs(diff_marks(vim.api.nvim_get_current_buf())) do
  local _, row, col, details = unpack(mark)
  if row == 1 and col == #"-- " and details.end_col == #"-- new" then
    comment_span_found = true
  end
end
assert(comment_span_found, "partial span missing for changed line starting with --")
pr.old_toggle()
wait_for(function()
  return #vim.api.nvim_list_wins() == 1
end, "comment-line side-by-side pair did not close")
vim.cmd.edit("file.txt")
pr.old_toggle()
wait_for(function()
  return #vim.api.nvim_list_wins() == 2 and buffer_lines_matching("pr%-base://") ~= nil
end, "side-by-side diff did not reopen after comment-line diff check")

vim.cmd.edit("nested/other.txt")
wait_for(function()
  return #vim.api.nvim_list_wins() == 1 and buffer_lines_matching("pr%-base://") == nil
end, "manual target buffer switch did not close side-by-side pair")

vim.cmd.edit("file.txt")
pr.old_toggle()
wait_for(function()
  return #vim.api.nvim_list_wins() == 2 and buffer_lines_matching("pr%-base://") ~= nil
end, "side-by-side diff did not reopen after manual target switch")
pr.next_file()
wait_for(function()
  return #vim.api.nvim_list_wins() == 1
    and buffer_lines_matching("pr%-base://") == nil
    and vim.api.nvim_buf_get_name(0):find("nested/deeper/more%.txt$", 1) ~= nil
end, "next file navigation did not close side-by-side pair")

vim.cmd.edit("file.txt")
pr.old_toggle()
wait_for(function()
  return #vim.api.nvim_list_wins() == 2 and buffer_lines_matching("pr%-base://") ~= nil
end, "side-by-side diff did not reopen after next-file navigation")

pr.toggle_diff_full_file()
wait_for(function()
  local windows = vim.api.nvim_list_wins()
  return #windows == 2
    and vim.wo[windows[1]].foldenable
    and vim.wo[windows[2]].foldenable
    and pr.config().diff.full_file
end, "full side-by-side diff turned folding off instead of opening the folds")
pr.toggle_diff_full_file()
wait_for(function()
  local windows = vim.api.nvim_list_wins()
  return #windows == 2 and vim.wo[windows[1]].foldenable and vim.wo[windows[2]].foldenable
end, "condensed side-by-side diff did not fold both windows")

pr.toggle_diff_layout()
wait_for(function()
  return #vim.api.nvim_list_wins() == 1 and buffer_lines_matching("pr%-diff://") ~= nil
end, "unified diff did not open")
assert(buffer_lines_matching("pr%-base://") == nil, "base split buffer stayed open after switching to unified diff")
local condensed_lines, diff_buf = buffer_lines_matching("pr%-diff://")
assert(diff_buf and vim.bo[diff_buf].filetype == "diff", "unified diff buffer filetype was wrong")
assert(has_line(condensed_lines, "diff --git base/file.txt head/file.txt"), "unified diff header was wrong")
assert(has_line(condensed_lines, "-base"), "unified diff old line missing")
assert(has_line(condensed_lines, "+base changed"), "unified diff new line missing")
-- condensed is folded, not cut: the distant line is there, behind a closed fold
local diff_win = vim.fn.bufwinid(diff_buf)
local distant_row = line_number(condensed_lines, " same5")
assert(distant_row, "the unified diff no longer holds the whole file")
local function fold_closed(row)
  return vim.api.nvim_win_call(diff_win, function()
    return vim.fn.foldclosed(row) ~= -1
  end)
end
assert(fold_closed(distant_row), "condensed unified diff did not fold the distant common line")
local changed_row = line_number(condensed_lines, "+base changed")
assert(not fold_closed(changed_row), "condensed unified diff folded a changed line")
assert(changed_row, "unified diff changed line row missing")
local changed_span_found = false
for _, mark in ipairs(diff_marks(diff_buf)) do
  local _, row, col, details = unpack(mark)
  if row == changed_row - 1 and col == 5 and details.end_col == #"+base changed" then
    changed_span_found = true
  end
end
assert(changed_span_found, "unified diff partial changed span missing")

pr.toggle_diff_full_file()
assert(not fold_closed(distant_row), "full unified diff did not open the fold")
assert(vim.wo[diff_win].foldenable, "full unified diff turned folding off, so zc cannot close a gap")
vim.api.nvim_win_call(diff_win, function()
  vim.api.nvim_win_set_cursor(diff_win, { distant_row, 0 })
  vim.cmd("normal! zc")
end)
assert(fold_closed(distant_row), "zc did not close one gap in a full unified diff")
assert(select(2, buffer_lines_matching("pr%-diff://")) == diff_buf, "the full-file toggle re-rendered the diff")
assert(pr.config().diff.full_file, "diff full-file toggle did not update config")
-- the folds are Vim's, so the stock fold keys drive them too
vim.api.nvim_win_call(diff_win, function()
  vim.cmd("normal! zM")
end)
assert(fold_closed(distant_row), "zM did not close the unified diff's fold")
vim.api.nvim_win_call(diff_win, function()
  vim.cmd("normal! zR")
end)

pr.old_toggle()
wait_for(function()
  return #vim.api.nvim_list_wins() == 1 and vim.api.nvim_buf_get_name(0):find("file%.txt$", 1) ~= nil
end, "old split did not close")
assert(vim.o.diffopt == before, "diffopt was not restored")

vim.cmd.edit("new.txt")
pr.old_toggle()
wait_for(function()
  return buffer_lines_matching("pr%-diff://") ~= nil
end, "unified diff did not open for added file")
local added_lines = buffer_lines_matching("pr%-diff://")
assert(has_line(added_lines, "diff --git base/new.txt head/new.txt"), "added unified diff header was wrong")
assert(has_line(added_lines, "new file mode"), "added unified diff did not show new-file mode")
assert(has_line(added_lines, "--- /dev/null"), "added unified diff did not show missing base file")
assert(has_line(added_lines, "+++ head/new.txt"), "added unified diff head header was wrong")
assert(has_line(added_lines, "+new one"), "added unified diff first line missing")
assert(has_line(added_lines, "+new two"), "added unified diff second line missing")
pr.old_toggle()
wait_for(function()
  return vim.api.nvim_buf_get_name(0):find("new%.txt$", 1) ~= nil
end, "added unified diff did not close")

-- Switching layout with no diff open now shows the diff rather than silently
-- changing a setting.
pr.toggle_diff_layout()
wait_for(function()
  return #vim.api.nvim_list_wins() == 2
end, "layout toggle did not open the diff when none was open")
local added_base_lines = buffer_lines_matching("pr%-base://")
assert(
  added_base_lines and #added_base_lines == 1 and added_base_lines[1] == "",
  "added file base buffer was not empty"
)
local _, added_base_buf = buffer_lines_matching("pr%-base://")
assert(added_base_buf, "added file base buffer handle missing")
vim.api.nvim_buf_delete(added_base_buf, { force = true })
wait_for(function()
  return #vim.api.nvim_list_wins() == 1 and buffer_lines_matching("pr%-base://") == nil
end, "closing added file base buffer did not close side-by-side pair")

pr.stop()

-- the mode is a key layer over a live session: flipping it must not reload
vim.keymap.set("n", "]c", "<Nop>", { desc = "user mapping" })
local mode_events = {}
vim.api.nvim_create_autocmd("User", {
  pattern = { "ReviewModeStart", "ReviewModeEnter", "ReviewModeLeave", "ReviewModeStop" },
  callback = function(args)
    mode_events[#mode_events + 1] = args.match
  end,
})

pr.start()
wait_for(function()
  return api.is_changed_file("file.txt")
end, "changed file map did not load for mode checks")
vim.cmd.edit("file.txt")
wait_for(function()
  return api.comment_count("file.txt") == 3 and #comment_marks() == 2
end, "comments did not load for mode checks")
assert(pr.is_in_mode(), "review mode was not entered on start")
assert(vim.g.review_mode == "mode", "review mode flag was wrong inside the mode")
assert(pr.mode_text() == "REVIEW", "mode text did not report REVIEW inside the mode")
assert(pr.mode_text({ label = "PR" }) == "PR", "mode text ignored a custom label")
assert(vim.fn.maparg("]c", "n", false, true).desc == "review-mode ]c", "mode key was not installed")
assert(has_value(mode_events, "ReviewModeStart"), "ReviewModeStart event did not fire")

pr.leave()
assert(not pr.is_in_mode(), "leaving did not clear the mode")
assert(api.is_active(), "leaving the mode must not end the review session")
assert(api.comment_count("file.txt") == 3, "leaving the mode dropped loaded comments")
assert(#comment_marks() == 2, "leaving the mode dropped comment signs")
assert(vim.fn.maparg("]c", "n", false, true).desc == "user mapping", "the user's own mapping was not restored on leave")
assert(vim.g.review_mode == "session", "review mode flag was wrong outside the mode")
assert(pr.mode_text() == "NORMAL", "mode text did not fall back to the vim mode when stepped out")
assert(pr.statusline():find("review", 1, true), "statusline lost the session while stepped out")
assert(has_value(mode_events, "ReviewModeLeave"), "ReviewModeLeave event did not fire")

pr.enter()
assert(pr.is_in_mode(), "re-entering the mode failed")
assert(vim.fn.maparg("]c", "n", false, true).desc == "review-mode ]c", "mode key was not reinstalled")
assert(has_value(mode_events, "ReviewModeEnter"), "ReviewModeEnter event did not fire")
pr.toggle()
assert(not pr.is_in_mode(), "toggle did not step out of the mode")
pr.toggle()
assert(pr.is_in_mode(), "toggle did not step back into the mode")

-- opt-in tab workspace: the review keeps its own tabpage across stepping out
pr.leave()
pr.config().mode.workspace = "tab"
local tabs_before = #vim.api.nvim_list_tabpages()
local origin_tab = vim.api.nvim_get_current_tabpage()
pr.enter()
assert(#vim.api.nvim_list_tabpages() == tabs_before + 1, "tab workspace did not open a tabpage")
local review_tab = vim.api.nvim_get_current_tabpage()
pr.leave()
assert(vim.api.nvim_get_current_tabpage() == origin_tab, "leaving did not return to the previous tabpage")
assert(vim.api.nvim_tabpage_is_valid(review_tab), "leaving the mode destroyed the review workspace")
pr.enter()
assert(vim.api.nvim_get_current_tabpage() == review_tab, "re-entering did not return to the review workspace")
pr.stop()
assert(not vim.api.nvim_tabpage_is_valid(review_tab), "stopping did not close the review workspace")
assert(has_value(mode_events, "ReviewModeStop"), "ReviewModeStop event did not fire")
assert(vim.g.review_mode == nil, "review mode flag was not cleared when the session ended")
assert(
  vim.fn.maparg("]c", "n", false, true).desc == "user mapping",
  "the user's own mapping was not restored when the session ended"
)
pr.config().mode.workspace = "inplace"
pcall(vim.keymap.del, "n", "]c")

-- the gutter base is global, so ending the session has to hand it back
local gitsigns_bases = {}
package.preload["gitsigns"] = function()
  return {
    change_base = function(base, global)
      gitsigns_bases[#gitsigns_bases + 1] = { base = base, global = global }
    end,
  }
end
pr.config().gitsigns.enabled = true
pr.start()
wait_for(function()
  return #gitsigns_bases >= 1
end, "gitsigns base was not set when review mode started")
assert(gitsigns_bases[1].base == "origin/main", "gitsigns base was not set to the PR base")
assert(gitsigns_bases[1].global == true, "gitsigns base was not set globally")
-- the merge-base lookup may set the base a second time before stop, so judge
-- the calls stop makes, not the second call overall
local before_stop = #gitsigns_bases
pr.stop()
wait_for(function()
  return #gitsigns_bases > before_stop
end, "gitsigns base was not restored when review mode stopped")
-- and nothing still in flight sets it again once stopped
vim.wait(100)
local last = gitsigns_bases[#gitsigns_bases]
assert(last.base == nil, "gitsigns base was not reset to the index on stop")
assert(last.global == true, "gitsigns base reset was not global")
pr.config().gitsigns.enabled = false
package.loaded["gitsigns"] = nil
package.preload["gitsigns"] = nil

-- a commit made during the review has to join the review
pr.start()
wait_for(function()
  return api.is_changed_file("file.txt")
end, "changed file map did not load for follow-HEAD checks")
wait_for(function()
  return vim.g.review_mode ~= nil
end, "review session did not start for follow-HEAD checks")
-- the reflog baseline is resolved by an async git rev-parse; committing before
-- it lands bakes the commit into the baseline and HEAD never looks moved
wait_for(function()
  return require("review_mode.state").state.head_log_stamp ~= nil
end, "follow-HEAD watcher did not record its reflog baseline")
assert(not api.is_changed_file("followed.txt"), "follow-HEAD fixture file already existed")
vim.fn.writefile({ "brand new" }, "followed.txt")
vim.system({ "git", "add", "followed.txt" }, { text = true }):wait()
vim.system({ "git", "commit", "-q", "-m", "followed" }, { text = true }):wait()
assert(not api.is_changed_file("followed.txt"), "review picked up the commit without being told HEAD moved")
wait_for(function()
  vim.api.nvim_exec_autocmds("FocusGained", {})
  return api.is_changed_file("followed.txt")
end, "review did not follow a commit made during the review")

-- Ending the session with the panel open must tear it down without re-entering
-- the close path through WinClosed.
vim.cmd.edit("file.txt")
pr.toggle_panel()
assert(pr.panel_is_open(), "panel did not open before stop")
pr.stop()
assert(not pr.panel_is_open(), "stopping the session left the panel open")
for _, winid in ipairs(vim.api.nvim_list_wins()) do
  assert(
    vim.bo[vim.api.nvim_win_get_buf(winid)].filetype ~= "review-thread",
    "stopping the session left a panel window behind"
  )
end
harness.done()
