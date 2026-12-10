-- fixture: gh pr
local harness = dofile(
  assert(os.getenv("REVIEW_MODE_PLUGIN_ROOT"), "REVIEW_MODE_PLUGIN_ROOT is required") .. "/scripts/lib/prelude.lua"
)
local wait_for = harness.wait_for

local pr = require("review_mode")
local api = require("review_mode.api")
pr.setup({
  gitsigns = { enabled = false },
  nvim_tree = { enabled = false },
  comments = { enabled = true },
  viewed = { enabled = false },
  auto_open_first_change = false,
})

local notices = {}
local notify = vim.notify
vim.notify = function(message, ...)
  notices[#notices + 1] = tostring(message)
  return notify(message, ...)
end

pr.start()
wait_for(function()
  return api.is_changed_file("file.txt")
end, "changed file map did not load")
api.discard_pending()

-- the session publishes where it can be reached from outside Neovim
local server_file = assert(api.server_path(), "no server path for the session")
wait_for(function()
  return vim.fn.filereadable(server_file) == 1
end, "the server address was not published")
assert(vim.fn.readfile(server_file)[1] == vim.v.servername, "published the wrong server address")

-- file.txt at the head: 1 one, 2 two, 3 "", 4 base changed, 5-9 same1-5, 10 tail;
-- its one hunk, context included, covers lines 1-7
local result = assert(api.import_pending({
  { path = "file.txt", match = "base changed", body = "anchored by text" },
  { path = "file.txt", start_line = 1, end_line = 2, body = "a range" },
  { path = "file.txt", line = 10, body = "outside the diff" },
  { path = "file.txt", match = "same", body = "ambiguous anchor" },
  { path = "file.txt", match = "not in the file", body = "missing anchor" },
  { path = "untouched.txt", line = 1, body = "not in the PR" },
  { path = "file.txt", line = 2, body = "   " },
}, { author = "devin" }))

assert(#result.accepted == 2, "expected 2 accepted, got " .. vim.inspect(result.accepted))
assert(
  result.accepted[1].start_line == 4 and result.accepted[1].end_line == 4,
  "the text anchor resolved to the wrong line"
)
assert(result.accepted[2].start_line == 1 and result.accepted[2].end_line == 2, "the range was not kept")
assert(#result.rejected == 5, "expected 5 rejected, got " .. vim.inspect(result.rejected))
local reasons = vim.tbl_map(function(entry)
  return entry.reason
end, result.rejected)
assert(reasons[1]:find("outside the PR diff", 1, true), "line 10 was not refused: " .. reasons[1])
assert(reasons[2]:find("matches 5 lines", 1, true), "an ambiguous anchor was not refused: " .. reasons[2])
assert(reasons[3]:find("matches 0 lines", 1, true), "a missing anchor was not refused: " .. reasons[3])
assert(reasons[4]:find("not a file changed", 1, true), "a file outside the PR was not refused: " .. reasons[4])
assert(reasons[5]:find("body", 1, true), "an empty body was not refused: " .. reasons[5])

-- only the accepted drafts were saved, marked with their author, and announced
local pending = api.pending()
assert(#pending == 2 and pending[1].author == "devin", "drafts were not saved with their author")
local threads = api.threads({ path = "file.txt", line = 4 })
local lines = api.render_threads(threads, { width = 60 })
local shown = table.concat(lines, "\n")
assert(
  shown:find("devin", 1, true) and shown:find("anchored by text", 1, true),
  "the draft is not shown as devin's: " .. shown
)
assert(
  notices[#notices]:find("devin added 2 pending comments (5 rejected)", 1, true),
  "no notice: " .. tostring(notices[#notices])
)

-- a draft made against another commit is refused whole, before anything is saved
local stale, err = api.import_pending({ { path = "file.txt", line = 2, body = "stale" } }, { commit = "0000000" })
assert(stale == nil and err:find("re-anchor", 1, true), "a stale commit was accepted: " .. tostring(err))
assert(#api.pending() == 2, "a refused import saved drafts")

-- the file entry point, as nvim --server --remote-expr calls it
local input = vim.fn.tempname()
vim.fn.writefile(
  { vim.json.encode({ author = "devin", drafts = { { path = "file.txt", line = 6, body = "from a file" } } }) },
  input
)
local decoded = vim.json.decode(api.import_pending_file(input))
assert(
  #decoded.accepted == 1 and decoded.accepted[1].start_line == 6,
  "the file import failed: " .. vim.inspect(decoded)
)
assert(#decoded.rejected == 0, "the file import rejected a good draft")
vim.fn.writefile({ "not json" }, input)
assert(vim.json.decode(api.import_pending_file(input)).error, "bad JSON did not report an error")

-- the bin script finds the session from the published address and imports
-- over nvim --server; run async, so this Neovim is free to answer it
local state_dir = vim.fn.stdpath("state")
local function run_script(args)
  local done
  vim.system(vim.list_extend({ os.getenv("REVIEW_MODE_PLUGIN_ROOT") .. "/bin/review-mode-pending" }, args), {
    text = true,
    env = { XDG_STATE_HOME = vim.fs.dirname(state_dir), NVIM_APPNAME = vim.fs.basename(state_dir) },
  }, function(out)
    done = out
  end)
  wait_for(function()
    return done ~= nil
  end, "the script did not finish")
  return done
end
local session = api.session()
vim.fn.writefile({
  vim.json.encode({ author = "devin", drafts = { { path = "file.txt", match = "same2", body = "via the script" } } }),
}, input)
local ran = run_script({ session.repo, tostring(session.pr), input })
assert(ran.code == 0, "the script failed: " .. tostring(ran.stderr) .. tostring(ran.stdout))
local printed = vim.json.decode(ran.stdout)
assert(printed.accepted[1].start_line == 6, "the script's import landed on the wrong line: " .. ran.stdout)
vim.fn.writefile({ vim.json.encode({ drafts = { { path = "file.txt", line = 10, body = "outside" } } }) }, input)
ran = run_script({ session.repo, tostring(session.pr), input })
assert(
  ran.code == 1 and ran.stdout:find("outside the PR diff", 1, true),
  "a rejection did not fail the script: " .. ran.stdout
)
ran = run_script({ "nobody/nothing", "1", input })
assert(
  ran.code == 2 and ran.stderr:find("no review session", 1, true),
  "a missing session was not reported: " .. ran.stderr
)

-- a Neovim held by a prompt does not hang the script: it gives up (exit 3), and
-- the request it queued, answered once Neovim is free, imports nothing
local before = #api.pending()
local busy_done
vim.fn.writefile({ vim.json.encode({ drafts = { { path = "file.txt", line = 2, body = "late" } } }) }, input)
vim.system(
  { os.getenv("REVIEW_MODE_PLUGIN_ROOT") .. "/bin/review-mode-pending", session.repo, tostring(session.pr), input },
  {
    text = true,
    env = {
      XDG_STATE_HOME = vim.fs.dirname(state_dir),
      NVIM_APPNAME = vim.fs.basename(state_dir),
      REVIEW_MODE_PENDING_TIMEOUT = "1",
    },
  },
  function(out)
    busy_done = out
  end
)
-- what a hit-enter prompt does to --server callers: nothing is answered
vim.uv.sleep(2500)
wait_for(function()
  return busy_done ~= nil
end, "the script did not give up on a busy Neovim")
assert(
  busy_done.code == 3 and busy_done.stderr:find("waiting on a prompt", 1, true),
  "no timeout: " .. busy_done.stderr
)
vim.wait(500)
assert(#api.pending() == before, "a request the script gave up on still imported drafts")
assert(
  vim.json.decode(api.import_pending_file(input, os.time() - 1)).error:find("stopped waiting", 1, true),
  "a request past its deadline was not refused"
)

-- the start notice fits the command line, giving up the base first
local plugin = require("review_mode")
local wide = plugin.start_notice(200)
assert(wide:find(" against ", 1, true), "a wide line lost the base: " .. wide)
local narrow = plugin.start_notice(#wide - 1)
assert(
  not narrow:find(" against ", 1, true) and narrow:find(session.repo, 1, true),
  "the base was not dropped first: " .. narrow
)
local tiny = plugin.start_notice(30)
assert(
  tiny:find("^Review Mode: #") and vim.fn.strdisplaywidth(tiny) <= 30,
  "the shortest notice is still too wide: " .. tiny
)

-- stopping withdraws the address
pr.stop()
assert(vim.fn.filereadable(server_file) == 0, "the server address outlived the session")
vim.notify = notify
api.discard_pending()
harness.done()
