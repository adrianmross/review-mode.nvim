-- Viewed/unviewed state for the PR's changed files, and the optional two-way
-- sync with GitHub's own viewed marks.
--
-- Refreshing signs and the file tree is not this module's business: it emits
-- "viewed_changed" and whoever owns the UI reacts. That is also what keeps this
-- module from having to require init.lua back.
local M = {}

local core = require("review_mode.state")
local db = require("review_mode.db")
local util = require("review_mode.util")
local hooks = require("review_mode.hooks")

local state = core.state
local gh_json_async = util.gh_json_async

-- The store is a sqlite db. state_path is honored as before, but read as the
-- base name: the db is <base>.db and a legacy <base>.json is imported once,
-- then renamed .migrated. The old json file held every PR's marks in one
-- read-modify-write; keyed rows make a write O(the PR), not O(everything).
local function store_paths()
  local base = state.config.viewed.state_path or vim.fs.joinpath(vim.fn.stdpath("state"), "review-mode-state")
  base = base:gsub("%.db$", ""):gsub("%.json$", "")
  return base .. ".db", base .. ".json"
end

function M.viewed_state_path()
  local db_path = store_paths()
  return db_path
end

-- Schema history. v1: marks + hunk_marks. A schema change is a new entry
-- here; user_version in the db header records where each store is, so old
-- stores upgrade in place instead of drifting into a wrong shape.
local MIGRATIONS = {
  [1] = [=[
CREATE TABLE IF NOT EXISTS marks (
  review_key TEXT NOT NULL,
  kind TEXT NOT NULL,
  path TEXT NOT NULL,
  value INTEGER NOT NULL DEFAULT 1,
  PRIMARY KEY (review_key, kind, path)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS hunk_marks (
  review_key TEXT NOT NULL,
  path TEXT NOT NULL,
  hunk_key TEXT NOT NULL,
  PRIMARY KEY (review_key, path, hunk_key)
) WITHOUT ROWID;
]=],
}

-- path-keyed so a fixture changing state_path between sessions re-ensures
local db_ready, db_broken = nil, false

local function insert_marks(key, kind, tbl, into)
  for path, value in pairs(tbl or {}) do
    into[#into + 1] = string.format(
      "INSERT OR REPLACE INTO marks VALUES (%s, %s, %s, %d);",
      db.esc(key),
      db.esc(kind),
      db.esc(path),
      value and 1 or 0
    )
  end
end

local function insert_hunks(key, hunks, into)
  for path, keys in pairs(hunks or {}) do
    for hunk_key in pairs(keys) do
      into[#into + 1] = string.format(
        "INSERT OR REPLACE INTO hunk_marks VALUES (%s, %s, %s);",
        db.esc(key),
        db.esc(path),
        db.esc(hunk_key)
      )
    end
  end
end

local function migrate_legacy(db_path, legacy_path)
  -- read_json_file's corrupt-aside convention carries over to the json half
  local legacy = util.read_json_file(legacy_path)
  if not legacy then
    return
  end
  local stmts = { "BEGIN;" }
  for key, entry in pairs(legacy) do
    if type(entry) == "table" then
      insert_marks(key, "viewed", entry.viewed, stmts)
      insert_marks(key, "queue", entry.sync_queue, stmts)
      insert_hunks(key, entry.hunks, stmts)
    end
  end
  stmts[#stmts + 1] = "COMMIT;"
  if db.run(db_path, table.concat(stmts, "\n")) then
    vim.uv.fs_rename(legacy_path, legacy_path .. ".migrated")
  end
end

local function ensure_db()
  local db_path, legacy_path = store_paths()
  if db_ready == db_path then
    return true
  end
  if db_broken then
    return false
  end
  if not db.available() then
    db_broken = true
    vim.notify("Review Mode: sqlite3 not found; viewed state lasts only for this session", vim.log.levels.WARN)
    return false
  end

  vim.fn.mkdir(vim.fs.dirname(db_path), "p")
  -- WAL so nvim, another nvim, and outside tools (a daemon refreshing marks)
  -- can share the db: readers never wait on writers and vice versa, and
  -- busy_timeout queues the writers. The mode persists in the db header.
  local out, err = db.run(db_path, "PRAGMA journal_mode = WAL;")
  if not out and vim.uv.fs_stat(db_path) then
    -- a file sqlite cannot open is kept aside once, like corrupt json was
    local aside = db_path .. ".corrupt-" .. os.time()
    if vim.uv.fs_rename(db_path, aside) then
      vim.notify("Review Mode: could not open " .. db_path .. "; kept it as " .. aside, vim.log.levels.WARN)
      out, err = db.run(db_path, "PRAGMA journal_mode = WAL;")
    end
  end
  if not out then
    db_broken = true
    vim.notify("Review Mode viewed state: " .. tostring(err), vim.log.levels.WARN)
    return false
  end

  local migrated, merr = db.migrate(db_path, MIGRATIONS)
  if not migrated then
    db_broken = true
    vim.notify("Review Mode viewed state: " .. tostring(merr), vim.log.levels.WARN)
    return false
  end

  migrate_legacy(db_path, legacy_path)
  db_ready = db_path
  return true
end

function M.load_viewed_store()
  if state.viewed_store then
    return state.viewed_store
  end

  local key = core.cache_key()
  local entry = { viewed = {}, sync_queue = {}, hunks = {} }
  if key and ensure_db() then
    local db_path = store_paths()
    local marks = db.query(db_path, "SELECT kind, path, value FROM marks WHERE review_key = " .. db.esc(key))
    for _, row in ipairs(marks or {}) do
      if row.kind == "viewed" then
        entry.viewed[row.path] = true
      else
        entry.sync_queue[row.path] = row.value ~= 0
      end
    end
    local hunks = db.query(db_path, "SELECT path, hunk_key FROM hunk_marks WHERE review_key = " .. db.esc(key))
    for _, row in ipairs(hunks or {}) do
      entry.hunks[row.path] = entry.hunks[row.path] or {}
      entry.hunks[row.path][row.hunk_key] = true
    end
  end

  state.viewed_store = key and { [key] = entry } or {}
  return state.viewed_store
end

function M.viewed_state_entry()
  local key = core.cache_key()
  if not key then
    return nil
  end

  local store = M.load_viewed_store()
  store[key] = store[key] or { viewed = {}, sync_queue = {} }
  store[key].viewed = store[key].viewed or {}
  store[key].sync_queue = store[key].sync_queue or {}
  return store[key]
end

function M.persist_viewed_state()
  if not state.config.viewed.enabled then
    return
  end
  local key = core.cache_key()
  if not key or not ensure_db() then
    return
  end

  state.viewed_store = state.viewed_store or {}
  state.viewed_store[key] = {
    viewed = state.viewed,
    sync_queue = state.viewed_sync_queue,
    hunks = state.hunk_viewed,
  }

  -- delete + reinsert for this key in one transaction: other PRs' rows are
  -- other rows, so another Neovim's marks can no longer be clobbered by a
  -- stale whole-file write
  local stmts = {
    "BEGIN;",
    "DELETE FROM marks WHERE review_key = " .. db.esc(key) .. ";",
    "DELETE FROM hunk_marks WHERE review_key = " .. db.esc(key) .. ";",
  }
  insert_marks(key, "viewed", state.viewed, stmts)
  insert_marks(key, "queue", state.viewed_sync_queue, stmts)
  insert_hunks(key, state.hunk_viewed, stmts)
  stmts[#stmts + 1] = "COMMIT;"

  local out, err = db.run(store_paths(), table.concat(stmts, "\n"))
  if not out then
    vim.notify("Review Mode viewed state: " .. tostring(err), vim.log.levels.WARN)
  end
end

function M.load_viewed_state()
  state.viewed = {}
  state.hunk_viewed = {}

  if not state.config.viewed.enabled then
    return
  end

  local entry = M.viewed_state_entry()
  if not entry then
    return
  end

  state.hunk_viewed = vim.deepcopy(entry.hunks or {})
  state.viewed = vim.deepcopy(entry.viewed or {})
  state.viewed_sync_queue = vim.deepcopy(entry.sync_queue or {})
end

function M.set_viewed_path(path, viewed)
  if not path or not state.config.viewed.enabled then
    return false
  end

  state.dir_totals = nil

  if viewed then
    state.viewed[path] = true
    return true
  end

  state.viewed[path] = nil
  return false
end

-- Hunk-level viewed ------------------------------------------------------------
-- GitHub only knows whole files. A hunk is remembered by a hash of its +/- lines
-- rather than its line number, so it stays viewed when an unrelated push shifts
-- it, and comes back unviewed exactly when its own content changes.

--- One key per hunk, from each hunk's +/- lines only, so context or "\ No
--- newline" lines (gitsigns may include them, git -U0 does not) never change it.
--- Identical hunks in one file get an occurrence suffix, so marking one does
--- not mark its twin.
function M.hunk_keys(bodies)
  local keys, seen = {}, {}
  for index, body in ipairs(bodies or {}) do
    local changed = vim.tbl_filter(function(line)
      return line:match("^[-+]") ~= nil
    end, body)
    local hash = vim.fn.sha256(table.concat(changed, "\n"))
    seen[hash] = (seen[hash] or 0) + 1
    keys[index] = seen[hash] > 1 and (hash .. "#" .. seen[hash]) or hash
  end
  return keys
end

function M.is_hunk_viewed(path, key)
  return key ~= nil and state.config.viewed.enabled and (state.hunk_viewed[path] or {})[key] == true
end

function M.set_hunk_viewed(path, key, viewed)
  if not path or not key or not state.config.viewed.enabled then
    return
  end
  state.hunk_viewed[path] = state.hunk_viewed[path] or {}
  state.hunk_viewed[path][key] = viewed and true or nil
  if vim.tbl_isempty(state.hunk_viewed[path]) then
    state.hunk_viewed[path] = nil
  end
  M.persist_viewed_state()
  hooks.emit("viewed_changed", { path = path, source = "hunk" })
end

--- viewed, total for a file's hunks; nil when its hunks are not loaded, viewed
--- tracking is off, or there is no path.
function M.hunk_progress(path)
  local keys = state.config.viewed.enabled and path and state.hunk_hashes[path]
  if not keys then
    return nil
  end
  local viewed = 0
  for _, key in ipairs(keys) do
    if M.is_hunk_viewed(path, key) then
      viewed = viewed + 1
    end
  end
  return viewed, #keys
end
-- End hunk-level viewed --------------------------------------------------------

function M.github_viewed_files_async(generation, after, viewed, callback)
  if state.provider ~= "github" then
    callback(nil, "GitHub viewed-state sync is not supported on GitLab yet")
    return
  end
  local owner, name = core.repo_parts()
  if not owner or not name or not state.pr then
    callback(nil, "could not determine GitHub repository or PR")
    return
  end

  local query = [[
query($owner: String!, $name: String!, $number: Int!, $after: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      id
      files(first: 100, after: $after) {
        pageInfo {
          hasNextPage
          endCursor
        }
        nodes {
          path
          viewerViewedState
        }
      }
    }
  }
}
]]

  local args = {
    "api",
    "graphql",
    "-f",
    "query=" .. query,
    "-F",
    "owner=" .. owner,
    "-F",
    "name=" .. name,
    "-F",
    "number=" .. tostring(state.pr),
  }

  if after then
    vim.list_extend(args, { "-F", "after=" .. after })
  end

  gh_json_async(args, function(result, err)
    if not core.is_current(generation) then
      return
    end

    if not result then
      callback(nil, err or "GitHub viewed state query failed")
      return
    end

    local pr = result.data and result.data.repository and result.data.repository.pullRequest
    local files = pr and pr.files
    if not pr or not files then
      callback(nil, "GitHub viewed state query returned no PR files")
      return
    end

    state.pr_node_id = pr.id
    for _, file in ipairs(files.nodes or {}) do
      if file.path and file.viewerViewedState == "VIEWED" then
        viewed[file.path] = true
      end
    end

    local page_info = files.pageInfo or {}
    if page_info.hasNextPage and page_info.endCursor then
      M.github_viewed_files_async(generation, page_info.endCursor, viewed, callback)
      return
    end

    callback(viewed, nil)
  end)
end

function M.apply_queued_viewed_changes()
  for path, viewed in pairs(state.viewed_sync_queue or {}) do
    M.set_viewed_path(path, viewed == true)
  end
end

--- Pull GitHub's viewed marks. merge_local (turning sync on, a forced sync):
--- marks made here that GitHub does not have are queued for it rather than
--- replaced by GitHub's set, so they are pushed instead of lost.
function M.sync_viewed_from_github_async(generation, force, merge_local)
  if
    not state.config.viewed.enabled
    or (not force and not state.config.viewed.sync)
    -- stamped like viewed_sync_loading: a query outlived by :ReviewModeRefresh
    -- never calls back, so a bare flag would stay set and block every sync
    or state.viewed_loading == generation
    or not state.repo
    or not state.pr
  then
    return
  end

  state.viewed_loading = generation
  M.github_viewed_files_async(generation, nil, {}, function(viewed, err)
    if state.viewed_loading == generation then
      state.viewed_loading = false
    end
    if not core.is_current(generation) then
      return
    end

    if not viewed then
      vim.notify("Review Mode viewed sync failed: " .. tostring(err or "unknown error"), vim.log.levels.WARN)
      return
    end

    if merge_local then
      for path in pairs(state.viewed) do
        if not viewed[path] and state.viewed_sync_queue[path] == nil then
          state.viewed_sync_queue[path] = true
        end
      end
    end
    state.viewed = viewed
    M.apply_queued_viewed_changes()
    M.persist_viewed_state()
    hooks.emit("viewed_changed", { path = nil, source = "github" })
    vim.schedule(function()
      M.flush_viewed_sync()
    end)
  end)
end

function M.github_pr_node_id_async(generation, callback)
  if state.provider ~= "github" then
    callback(nil, "GitHub viewed-state sync is not supported on GitLab yet")
    return
  end
  if state.pr_node_id then
    callback(state.pr_node_id, nil)
    return
  end

  local owner, name = core.repo_parts()
  if not owner or not name or not state.pr then
    callback(nil, "could not determine GitHub repository or PR")
    return
  end

  local query = [[
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      id
    }
  }
}
]]

  -- gh's own response cache. A PR's node id never changes, so this one is safe
  -- to serve stale and is the only repeating gh read here that is: the viewed
  -- state itself must not be, or a mark made on github.com would not show up.
  -- (`--cache` is a flag of `gh api` alone -- `gh pr view` and `gh repo view`
  -- reject it, verified against gh 2.72.0.)
  local args = {
    "api",
    "graphql",
    "-f",
    "query=" .. query,
    "-F",
    "owner=" .. owner,
    "-F",
    "name=" .. name,
    "-F",
    "number=" .. tostring(state.pr),
  }

  gh_json_async(vim.list_extend(args, util.gh_cache_args()), function(result, err)
    if not core.is_current(generation) then
      return
    end

    local pr_id = result
      and result.data
      and result.data.repository
      and result.data.repository.pullRequest
      and result.data.repository.pullRequest.id
    state.pr_node_id = pr_id
    callback(pr_id, pr_id and nil or err or "GitHub PR id query failed")
  end)
end

function M.queue_viewed_sync(path, viewed)
  if not path then
    return
  end

  state.viewed_sync_queue[path] = viewed == true
  M.persist_viewed_state()
end

--- Drop path from the queue once `viewed` reached GitHub -- only if that is
--- still what is queued: a toggle made while the mutation was in flight queued
--- the opposite, and that one has not been sent.
function M.clear_queued_viewed_sync(path, viewed)
  if not path or state.viewed_sync_queue[path] == nil or state.viewed_sync_queue[path] ~= (viewed == true) then
    return
  end

  state.viewed_sync_queue[path] = nil
  M.persist_viewed_state()
end

function M.sync_viewed_path_to_github_async(path, viewed, opts)
  opts = opts or {}
  local function done(ok)
    if opts.on_done then
      opts.on_done(ok)
    end
  end

  if not state.config.viewed.enabled or not state.config.viewed.sync or not path then
    done(false)
    return
  end

  local generation = state.generation
  M.github_pr_node_id_async(generation, function(pr_id, err)
    if not pr_id then
      M.queue_viewed_sync(path, viewed)
      vim.notify("Review Mode viewed sync queued: " .. tostring(err or "unknown error"), vim.log.levels.WARN)
      done(false)
      return
    end

    local field = viewed and "markFileAsViewed" or "unmarkFileAsViewed"
    local mutation = string.format(
      [[
mutation($pullRequestId: ID!, $path: String!) {
  %s(input: {pullRequestId: $pullRequestId, path: $path}) {
    clientMutationId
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
      "pullRequestId=" .. pr_id,
      "-F",
      "path=" .. path,
    }, function(result, mutation_err)
      if not core.is_current(generation) then
        return
      end

      if not result then
        M.queue_viewed_sync(path, viewed)
        vim.notify("Review Mode viewed sync queued: " .. tostring(mutation_err or "unknown error"), vim.log.levels.WARN)
        done(false)
        return
      end

      M.clear_queued_viewed_sync(path, viewed)
      done(true)
    end)
  end)
end

-- The guard holds the generation that owns the in-flight write rather than a
-- bare flag. Stale callbacks bail on core.is_current() without reaching on_done, and
-- M.refresh() bumps the generation without resetting state, so a boolean would
-- stay set forever and wedge every later flush. Stamping it means a new
-- generation simply does not match, and a late callback cannot clear a guard
-- that a newer flush now owns. A flush asked for while one is in flight is
-- remembered in viewed_sync_pending and run once the in-flight one settles.
function M.flush_viewed_sync()
  if not state.config.viewed.enabled or not state.config.viewed.sync then
    return
  end
  if state.viewed_sync_loading == state.generation then
    state.viewed_sync_pending = true
    return
  end
  state.viewed_sync_pending = false
  if vim.tbl_isempty(state.viewed_sync_queue) then
    return
  end

  local path, viewed = next(state.viewed_sync_queue)
  if not path then
    return
  end

  local generation = state.generation
  state.viewed_sync_loading = generation
  M.sync_viewed_path_to_github_async(path, viewed, {
    on_done = function(ok)
      if state.viewed_sync_loading ~= generation then
        return
      end

      state.viewed_sync_loading = nil
      -- a failed entry stays queued for the next sync rather than spinning
      -- here, unless another flush was asked for while this one was in flight
      if state.viewed_sync_pending or (ok and not vim.tbl_isempty(state.viewed_sync_queue)) then
        M.flush_viewed_sync()
      end
    end,
  })
end

return M
