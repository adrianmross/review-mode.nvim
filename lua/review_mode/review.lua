-- Pending review comments and review submission.
--
-- Drafts live on disk, one file per PR, so a half-written review survives
-- restarting Neovim. Nothing here touches GitHub until submit(), which sends
-- every draft plus the review body in one POST to the reviews endpoint and only
-- forgets the drafts once GitHub has accepted them.
--
-- Replies cannot be batched: the reviews endpoint only takes new comments, so
-- replies keep posting immediately. A pending review already open on GitHub
-- (web UI, another client) blocks the batch POST — GitHub allows one per user —
-- so the drafts then join it as review threads and it is what gets submitted,
-- which is what the web UI does with its own pending review.
local M = {}

local core = require("review_mode.state")
local db = require("review_mode.db")
local util = require("review_mode.util")
local hooks = require("review_mode.hooks")
local github = require("review_mode.github")
local ci = require("review_mode.ci")
local viewed = require("review_mode.viewed")
local comments_ui = require("review_mode.comments")

local state = core.state

M.review_events = { COMMENT = true, APPROVE = true, REQUEST_CHANGES = true }

local function store_key()
  local owner, name = core.repo_parts()
  if not owner or not state.pr then
    return nil
  end
  return string.format("%s_%s_%s", owner, name, state.pr):gsub("[^%w_.-]", "_")
end

-- the per-PR path stem under review-mode-reviews/: the drafts json lived here
-- (kept around for the one-time import) and the session's .server file still
-- names itself from it
local function store_path()
  local key = store_key()
  return key and vim.fs.joinpath(vim.fn.stdpath("state"), "review-mode-reviews", key .. ".json")
end

M.store_path = store_path

-- Where the running Neovim's server address is published for this PR, so a
-- tool outside Neovim can reach the session (nvim --server <addr>
-- --remote-expr) instead of typing keys into it or writing the draft file.
local function server_path()
  local path = store_path()
  return path and (path:gsub("%.json$", ".server"))
end

M.server_path = server_path

-- remembered when written: by the stop event the session has dropped its PR
local published

local function withdraw_server()
  if published and vim.fn.filereadable(published) == 1 and vim.fn.readfile(published)[1] == vim.v.servername then
    vim.uv.fs_unlink(published)
  end
  published = nil
end

local function publish_server()
  local path = server_path()
  if path and vim.v.servername ~= "" and path ~= published then
    withdraw_server()
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    vim.fn.writefile({ vim.v.servername }, path)
    published = path
  end
end

-- the repo and PR may only be known once comments load, so publish on both
hooks.on("start", publish_server)
hooks.on("comments_loaded", publish_server)
hooks.on("stop", withdraw_server)

--- Pending drafts for the current PR, oldest first. Loaded once per session;
--- save() writes through to the db, so a render loop can list() freely.
function M.list()
  if state.review_drafts then
    return state.review_drafts
  end
  state.review_drafts = {}
  local key = store_key()
  if not key or not db.ensure_store() then
    return state.review_drafts
  end
  local db_path = db.store_paths()
  local data = db.payload_get(db_path, key, "drafts")
  if data then
    local ok, decoded = pcall(vim.json.decode, data)
    state.review_drafts = (ok and type(decoded) == "table" and decoded.drafts) or {}
    return state.review_drafts
  end
  -- first read after the db took over: adopt the json drafts file, then drop it
  local legacy_path = store_path()
  local legacy = legacy_path and util.read_json_file(legacy_path)
  if legacy and legacy.drafts then
    state.review_drafts = legacy.drafts
    if db.payload_put(db_path, key, "drafts", vim.json.encode(legacy)) then
      vim.uv.fs_rename(legacy_path, legacy_path .. ".migrated")
    end
  end
  return state.review_drafts
end

local function save(drafts)
  local key = store_key()
  if not key then
    return false
  end
  state.review_drafts = drafts
  if db.ensure_store() then
    db.payload_put(db.store_paths(), key, "drafts", #drafts > 0 and vim.json.encode({ drafts = drafts }) or nil)
  end
  hooks.emit("pending_changed", { count = #drafts })
  return true
end

--- False where a draft could not be queued (GitLab, a local review), so a UI
--- need not offer it only to refuse.
function M.can_queue()
  return state.provider == "github" and store_key() ~= nil
end

--- Queue a comment for the next review. Returns the draft, or nil and an error.
function M.add(opts)
  if state.provider ~= "github" then
    return nil, require("review_mode.providers").unsupported("Pending review comments")
  end
  opts = opts or {}
  local body = util.trim(opts.body)
  local first = tonumber(opts.start_line) or tonumber(opts.line)
  local last = tonumber(opts.end_line) or tonumber(opts.line) or first
  if not opts.path or body == "" or not first then
    return nil, "path, line and body are required"
  end
  if not store_key() then
    return nil, "no review session"
  end

  local drafts = M.list()
  local draft = {
    id = tostring(vim.uv.hrtime()),
    path = opts.path,
    start_line = math.min(first, last),
    end_line = math.max(first, last),
    side = "RIGHT",
    body = body,
    created_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
  }
  drafts[#drafts + 1] = draft
  save(drafts)
  return draft
end

function M.remove(id)
  local drafts = M.list()
  for index, draft in ipairs(drafts) do
    if draft.id == id then
      table.remove(drafts, index)
      return save(drafts)
    end
  end
  return false
end

-- The right-side line ranges GitHub accepts comments on in a file: every hunk
-- of the PR diff, context lines included. Read from git directly so it holds
-- whether or not the file's hunks have loaded.
local function commentable_ranges(path)
  local result = vim
    .system(require("review_mode.git").diff({ "-U3", core.diff_range(), "--", path }), { cwd = state.root, text = true })
    :wait()
  if result.code ~= 0 then
    return nil, vim.trim(result.stderr or "git diff failed")
  end
  local ranges = {}
  for start, count in (result.stdout or ""):gmatch("\n@@ %-[%d,]+ %+(%d+),?(%d*) @@") do
    local first, n = tonumber(start), tonumber(count ~= "" and count or "1")
    if n > 0 then
      ranges[#ranges + 1] = { first, first + n - 1 }
    end
  end
  return ranges
end

local function in_ranges(ranges, first, last)
  for _, range in ipairs(ranges) do
    if first >= range[1] and last <= range[2] then
      return true
    end
  end
  return false
end

-- The one line of `path` (at the reviewed head) containing `text`, or nil and
-- why not. A text anchor survives the PR moving where a line number does not.
local function find_line(path, text)
  local file = vim.fs.joinpath(state.root, path)
  if vim.fn.filereadable(file) ~= 1 then
    return nil, "file not found at the reviewed head"
  end
  local hits = {}
  for index, line in ipairs(vim.fn.readfile(file)) do
    if line:find(text, 1, true) then
      hits[#hits + 1] = index
    end
  end
  if #hits ~= 1 then
    return nil, string.format("%q matches %d lines, not exactly one", text, #hits)
  end
  return hits[1]
end

--- Queue several drafts at once, checking each before saving any of it:
--- the file must be in the PR, the lines inside its diff (where GitHub accepts
--- a comment), and, when opts.commit is given, the session must be reviewing
--- that commit. A draft is { path, body, line | start_line+end_line |
--- match [+ end_match] }: match is text on exactly one line, resolved at the
--- reviewed head. opts.author marks who wrote them (shown instead of "you").
--- Returns { accepted = { drafts }, rejected = { { draft, reason } } }, or nil
--- and an error when nothing could be checked.
function M.import(drafts, opts)
  opts = opts or {}
  if state.provider ~= "github" then
    return nil, require("review_mode.providers").unsupported("Pending review comments")
  end
  if not store_path() or not state.root then
    return nil, "no review session"
  end
  if opts.commit and state.head and not vim.startswith(state.head, opts.commit) then
    return nil,
      string.format("the session reviews %s, not %s; re-anchor the drafts", state.head:sub(1, 12), opts.commit)
  end

  local accepted, rejected, ranges_by_path = {}, {}, {}
  for _, draft in ipairs(drafts or {}) do
    local function reject(reason)
      rejected[#rejected + 1] = { draft = draft, reason = reason }
    end
    local path, body = draft.path, util.trim(draft.body)
    local first = tonumber(draft.start_line) or tonumber(draft.line)
    local last = tonumber(draft.end_line) or tonumber(draft.line) or first
    local err
    if type(path) ~= "string" or body == "" then
      reject("path and body are required")
    elseif not state.files[path] then
      reject("not a file changed in this PR")
    else
      if draft.match then
        first, err = find_line(path, draft.match)
        last = first
        if first and draft.end_match then
          last, err = find_line(path, draft.end_match)
        end
      end
      if not first or not last then
        reject(err or "a line, a start_line/end_line or a match is required")
      else
        first, last = math.min(first, last), math.max(first, last)
        if ranges_by_path[path] == nil then
          ranges_by_path[path] = commentable_ranges(path) or false
        end
        if not ranges_by_path[path] or not in_ranges(ranges_by_path[path], first, last) then
          reject(string.format("lines %d-%d are outside the PR diff, where GitHub refuses a comment", first, last))
        else
          accepted[#accepted + 1] = {
            id = tostring(vim.uv.hrtime()) .. "-" .. #accepted,
            path = path,
            start_line = first,
            end_line = last,
            side = "RIGHT",
            body = body,
            author = opts.author,
            created_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
          }
        end
      end
    end
  end

  if #accepted > 0 then
    local all = M.list()
    vim.list_extend(all, accepted)
    save(all)
    vim.notify(
      string.format(
        "%s added %d pending comment%s%s · <leader>rs to review",
        opts.author or "Review Mode",
        #accepted,
        #accepted == 1 and "" or "s",
        #rejected > 0 and string.format(" (%d rejected)", #rejected) or ""
      )
    )
  end
  return { accepted = accepted, rejected = rejected }
end

--- Replace a draft's body. Returns true, or false and an error.
function M.update(id, body)
  body = util.trim(body)
  if body == "" then
    return false, "a pending comment needs a body"
  end
  local drafts = M.list()
  for _, draft in ipairs(drafts) do
    if draft.id == id then
      draft.body = body
      return save(drafts)
    end
  end
  return false, "pending comment not found"
end

function M.discard()
  return save({})
end

-- Comments posted but not yet answered by GitHub. Session-only: each one is
-- removed again when its request settles, success or failure.
local sending = {}

--- Show `comment` (the flat stored shape, with path) at once, marked sending,
--- until M.settle_sending(comment) removes it.
function M.add_sending(comment)
  comment.is_sending = true
  sending[#sending + 1] = comment
  return comment
end

function M.settle_sending(comment)
  for index, entry in ipairs(sending) do
    if entry == comment then
      table.remove(sending, index)
      return
    end
  end
end

--- `comments` (a path's loaded comments) with that path's drafts appended in
--- the same flat shape, so the thread renderer and signs show them as pending,
--- along with any comments still on their way to GitHub.
function M.with_pending(comments, path)
  local out = comments
  for _, comment in ipairs(sending) do
    if comment.path == path then
      out = out == comments and vim.list_extend({}, comments or {}) or out
      out[#out + 1] = comment
    end
  end
  for _, draft in ipairs(M.list()) do
    if draft.path == path then
      out = out == comments and vim.list_extend({}, comments or {}) or out
      out[#out + 1] = {
        id = "pending:" .. draft.id,
        draft_id = draft.id,
        thread_id = "pending:" .. draft.id,
        path = path,
        line = draft.end_line,
        start_line = draft.start_line ~= draft.end_line and draft.start_line or nil,
        body = draft.body,
        user = { login = draft.author or "you" },
        author = draft.author,
        created_at = draft.created_at,
        is_pending = true,
      }
    end
  end
  return out
end

local function settle_success(event, drafts, url, callback)
  -- keep anything drafted while the request was in flight
  local sent = {}
  for _, draft in ipairs(drafts) do
    sent[draft.id] = true
  end
  save(vim.tbl_filter(function(draft)
    return not sent[draft.id]
  end, M.list()))
  hooks.emit("review_submitted", { event = event, count = #drafts, url = url })
  github.load_comments_async({ force = true })
  callback(true, nil, url)
end

-- Merge into a pending review ------------------------------------------------
-- REST cannot add a comment to a pending review: threads go on through
-- GraphQL's addPullRequestReviewThread, the same call the web UI makes, and a
-- submitPullRequestReview submits what they joined.

local PENDING_REVIEW = [[
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      id
      reviews(last: 20, states: [PENDING]) {
        nodes {
          id
          state
        }
      }
    }
  }
}
]]

local ADD_THREAD = [[
mutation($pr: ID!, $path: String!, $body: String!, $line: Int!, $startLine: Int, $side: DiffSide!, $startSide: DiffSide) {
  addPullRequestReviewThread(
    input: {
      pullRequestId: $pr,
      path: $path,
      body: $body,
      line: $line,
      side: $side,
      startLine: $startLine,
      startSide: $startSide
    }
  ) {
    thread {
      id
    }
  }
}
]]

local SUBMIT_REVIEW = [[
mutation($review: ID!, $event: PullRequestReviewEvent!, $body: String) {
  submitPullRequestReview(input: { pullRequestReviewId: $review, event: $event, body: $body }) {
    pullRequestReview {
      id
      state
      url
    }
  }
}
]]

local function graphql_error(result, err, fallback)
  local first = result and result.errors and result.errors[1]
  if not result or first then
    return (first and first.message) or err or fallback
  end
  return nil
end

--- The PR's and the viewer's pending review's node ids, or nil and why not.
local function pending_review(callback)
  local owner, name = core.repo_parts()
  if not owner or not name or not state.pr then
    return callback(nil, "could not determine GitHub repository or PR")
  end
  util.gh_json_async({
    "api",
    "graphql",
    "-f",
    "query=" .. PENDING_REVIEW,
    "-F",
    "owner=" .. owner,
    "-F",
    "name=" .. name,
    "-F",
    "number=" .. tostring(state.pr),
  }, function(result, err)
    local failure = graphql_error(result, err, "GitHub returned no pending review")
    local pull = result and result.data and result.data.repository and result.data.repository.pullRequest
    local reviews = pull and pull.reviews and pull.reviews.nodes
    if failure or not reviews then
      return callback(nil, failure or "GitHub returned no pending review")
    end
    for _, review in ipairs(reviews) do
      if review.state == "PENDING" then
        return callback({ pr = pull.id, review = review.id }, nil)
      end
    end
    callback(nil, "the pending review GitHub reported was not found")
  end)
end

local function attach_draft(pr_id, draft, callback)
  local side = draft.side or "RIGHT"
  local args = {
    "api",
    "graphql",
    "-f",
    "query=" .. ADD_THREAD,
    "-F",
    "pr=" .. pr_id,
    "-F",
    "path=" .. draft.path,
    "-F",
    "body=" .. draft.body,
    "-F",
    "line=" .. tostring(draft.end_line),
    "-F",
    "side=" .. side,
  }
  if draft.start_line and draft.start_line < draft.end_line then
    vim.list_extend(args, { "-F", "startLine=" .. tostring(draft.start_line), "-F", "startSide=" .. side })
  end
  util.gh_json_async(args, function(result, err)
    local failure = graphql_error(result, err, "could not attach the comment")
    callback(failure == nil, failure)
  end)
end

-- One at a time, so the threads land in draft order and a failure names the
-- draft it stopped on.
local function attach_drafts(pr_id, drafts, index, callback)
  if index > #drafts then
    return callback(true, nil)
  end
  attach_draft(pr_id, drafts[index], function(ok, err)
    if not ok then
      return callback(false, string.format("%s:%d: %s", drafts[index].path, drafts[index].end_line, err))
    end
    attach_drafts(pr_id, drafts, index + 1, callback)
  end)
end

local function submit_pending(review_id, event, body, callback)
  util.gh_json_async({
    "api",
    "graphql",
    "-f",
    "query=" .. SUBMIT_REVIEW,
    "-F",
    "review=" .. review_id,
    "-F",
    "event=" .. event,
    "-F",
    "body=" .. body,
  }, function(result, err)
    local failure = graphql_error(result, err, "could not submit the pending review")
    local review = result
      and result.data
      and result.data.submitPullRequestReview
      and result.data.submitPullRequestReview.pullRequestReview
    callback(failure == nil, failure, review and review.url)
  end)
end

local function merge_into_pending_review(event, body, drafts, callback)
  pending_review(function(ids, err)
    if not ids then
      return callback(false, err)
    end
    attach_drafts(ids.pr, drafts, 1, function(ok, attach_err)
      if not ok then
        return callback(
          false,
          attach_err .. " — the drafts before it are already on the pending review; finish it on github.com"
        )
      end
      submit_pending(ids.review, event, body, function(done, submit_err, url)
        if not done then
          return callback(false, submit_err .. " — the drafts are on the pending review on github.com")
        end
        settle_success(event, drafts, url, callback)
      end)
    end)
  end)
end
-- End merge into a pending review ---------------------------------------------

local function payload(event, body, drafts, commit_id)
  local comments = {}
  for _, draft in ipairs(drafts) do
    local comment = { path = draft.path, line = draft.end_line, side = draft.side or "RIGHT", body = draft.body }
    if draft.start_line and draft.start_line < draft.end_line then
      comment.start_line = draft.start_line
      comment.start_side = comment.side
    end
    comments[#comments + 1] = comment
  end
  -- an empty Lua table encodes as {}, which GitHub rejects as `comments`
  local out = { commit_id = commit_id, event = event, comments = #comments > 0 and comments or nil }
  if body ~= "" then
    out.body = body
  end
  return out
end

local function post(event, body, drafts, commit_id, callback)
  local input = vim.fn.tempname()
  vim.fn.writefile({ vim.json.encode(payload(event, body, drafts, commit_id)) }, input)
  util.gh_json_async({
    "api",
    string.format("repos/%s/pulls/%s/reviews", state.repo, state.pr),
    "--method",
    "POST",
    "--input",
    input,
  }, function(result, err)
    vim.uv.fs_unlink(input)
    if not result then
      if err and err:find("one pending review", 1, true) then
        return merge_into_pending_review(event, body, drafts, callback)
      end
      callback(false, err or "review submission failed")
      return
    end
    settle_success(event, drafts, util.html_url(result), callback)
  end)
end

-- Readiness ---------------------------------------------------------------------
-- What the review has not covered yet, from state already in memory. Nothing
-- here may reach the network: it runs inside the submit confirmation, and a
-- signal that is not loaded (hunks, CI) simply counts nothing.

local function overlaps(first, last, other_first, other_last)
  return first <= other_last and other_first <= last
end

-- A comment of yours covering any line of first..last: a posted one GitHub says
-- you wrote, or one of `drafts` (passed in so list() is hit once per check).
local function commented_on(path, first, last, drafts)
  for _, comment in ipairs(state.comments[path] or {}) do
    local line = tonumber(comment.line)
    if comment.viewer_did_author == true and line then
      if overlaps(tonumber(comment.start_line) or line, line, first, last) then
        return true
      end
    end
  end
  for _, draft in ipairs(drafts) do
    if draft.path == path and overlaps(draft.start_line, draft.end_line, first, last) then
      return true
    end
  end
  return false
end

local function on_changed_line(path, first, last)
  for _, range in ipairs(state.hunk_ranges[path] or {}) do
    if overlaps(range[1], range[2], first, last) then
      return true
    end
  end
  return false
end

--- Counts of what is left: { unviewed_files, unviewed_hunks, ci_failures,
--- unresolved_threads, pending }. unviewed_hunks counts the not-viewed hunks of
--- the unviewed files whose hunks are loaded; ci_failures counts failure
--- annotations on a changed line with no comment of yours over it, and is 0
--- until CI annotations have loaded.
function M.readiness()
  local drafts = M.list()
  local out = { unviewed_files = 0, unviewed_hunks = 0, ci_failures = 0, unresolved_threads = 0, pending = #drafts }
  for _, path in ipairs(state.file_order) do
    if state.config.viewed.enabled and not state.viewed[path] then
      out.unviewed_files = out.unviewed_files + 1
      local done, total = viewed.hunk_progress(path)
      out.unviewed_hunks = out.unviewed_hunks + ((total or 0) - (done or 0))
    end
    for _, annotation in ipairs(ci.annotations(path)) do
      local first, last = annotation.start_line, annotation.end_line
      if
        annotation.severity == vim.diagnostic.severity.ERROR
        and on_changed_line(path, first, last)
        and not commented_on(path, first, last, drafts)
      then
        out.ci_failures = out.ci_failures + 1
      end
    end
  end
  for path, list in pairs(state.comments) do
    for _, thread in ipairs(comments_ui.threads(list, path)) do
      if not thread.is_resolved then
        out.unresolved_threads = out.unresolved_threads + 1
      end
    end
  end
  return out
end
-- End readiness -----------------------------------------------------------------

--- Submit every pending draft as one review. opts.event is COMMENT, APPROVE or
--- REQUEST_CHANGES (any case). Drafts are cleared only after GitHub accepts it.
function M.submit(opts, callback)
  if state.provider ~= "github" then
    return (callback or function() end)(false, require("review_mode.providers").unsupported("Submitting a review"))
  end
  opts = opts or {}
  callback = callback or function() end
  local event = tostring(opts.event or "COMMENT"):upper()
  local body = util.trim(opts.body)

  if not state.active or not state.repo or not state.pr then
    return callback(false, "start Review Mode first")
  end
  if not M.review_events[event] then
    return callback(false, "unknown review event " .. event)
  end

  local drafts = M.list()
  -- GitHub wants a body for REQUEST_CHANGES, and for a COMMENT review that has
  -- no inline comments to carry it.
  if body == "" and (event == "REQUEST_CHANGES" or (event == "COMMENT" and #drafts == 0)) then
    return callback(false, event .. " needs a review body")
  end

  -- state.head is the sha the session loaded with, followed only when local
  -- HEAD moves; a push to the PR touches neither, so ask GitHub fresh rather
  -- than anchor the review to a commit whose diff may no longer hold the
  -- drafted lines. state.head stays the fallback for a failed lookup.
  util.system_async(
    { "gh", "pr", "view", state.pr, "--json", "headRefOid", "-q", ".headRefOid" },
    { env = util.gh_env() },
    function(sha, err)
      local commit_id = sha ~= nil and sha ~= "" and sha or state.head
      if not commit_id then
        return callback(false, err or "could not determine PR head SHA")
      end
      if state.head and commit_id ~= state.head then
        vim.notify("Review Mode: the PR head moved since this session loaded", vim.log.levels.WARN)
      end
      state.head = commit_id
      post(event, body, drafts, commit_id, callback)
    end
  )
end

return M
