-- fixture: gh pr REVIEW_MODE_PENDING_REVIEW=1 REVIEW_MODE_GH_LOG={tmp}/gh.log
-- fixture: gh pr REVIEW_MODE_REVIEW_CAPTURE={tmp}/review.json REVIEW_MODE_HEAD_OID=def456
local harness = dofile(
  assert(os.getenv("REVIEW_MODE_PLUGIN_ROOT"), "REVIEW_MODE_PLUGIN_ROOT is required") .. "/scripts/lib/prelude.lua"
)

local wait_for = harness.wait_for

local notified = {}
local original_notify = vim.notify
vim.notify = function(message, level, opts)
  notified[#notified + 1] = tostring(message)
  return original_notify(message, level, opts)
end

local function notification_with(needle)
  for _, message in ipairs(notified) do
    if message:find(needle, 1, true) then
      return message
    end
  end
  return nil
end

local pr = require("review_mode")
local api = require("review_mode.api")
pr.setup({
  gitsigns = { enabled = false },
  nvim_tree = { enabled = false },
  comments = { enabled = true },
  viewed = { enabled = false },
  auto_open_first_change = false,
})

pr.start()
wait_for(function()
  return api.is_changed_file("file.txt")
end, "changed file map did not load")
api.discard_pending()

local function submit(opts)
  local done
  api.submit_review(opts, function(ok, err, url)
    done = { ok = ok, err = err, url = url }
  end)
  wait_for(function()
    return done ~= nil
  end, "submit never called back")
  return done
end

if os.getenv("REVIEW_MODE_PENDING_REVIEW") == "1" then
  local gh_log = assert(os.getenv("REVIEW_MODE_GH_LOG"), "REVIEW_MODE_GH_LOG is required")

  assert(api.add_pending({ path = "file.txt", start_line = 2, end_line = 3, body = "merge me" }))
  assert(api.add_pending({ path = "file.txt", line = 5, body = "and me" }))

  -- the batch POST is refused while GitHub holds a pending review, so the
  -- drafts go on it as threads and it is submitted instead
  local done = submit({ event = "COMMENT", body = "" })
  assert(done.ok == true, "merging into the pending review failed: " .. tostring(done.err))
  assert(done.url == "https://github.com/owner/repo/pull/123#pullrequestreview-999", "the merged review lost its link")
  assert(#api.pending() == 0, "a merged submission kept the drafts")

  local log = table.concat(vim.fn.readfile(gh_log), "\n")
  local threads = 0
  for _ in log:gmatch("addThread") do
    threads = threads + 1
  end
  assert(threads == 2, "drafts did not join the pending review as threads: " .. log)
  assert(log:find("startLine=2", 1, true) and log:find("line=3", 1, true), "the range draft lost its range")
  assert(log:find("line=5", 1, true), "the line draft lost its line")
  assert(log:find("submitPullRequestReview", 1, true), "the pending review was never submitted")
  assert(log:find("review=PRR_pending", 1, true), "submit named no pending review")
  assert(log:find("event=COMMENT", 1, true), "submit event was wrong")
else
  local capture = assert(os.getenv("REVIEW_MODE_REVIEW_CAPTURE"), "REVIEW_MODE_REVIEW_CAPTURE is required")

  assert(api.add_pending({ path = "file.txt", line = 2, body = "a note" }))
  local done = submit({ event = "COMMENT", body = "" })
  assert(done.ok == true, "submit failed: " .. tostring(done.err))

  -- the session loaded GH_REVIEW_HEAD=abc123 but the PR head has since moved;
  -- the review anchors to what GitHub reports now, not the stale sha
  assert(notification_with("head moved"), "a moved head was not flagged")
  local sent = vim.json.decode(table.concat(vim.fn.readfile(capture), "\n"))
  assert(sent.commit_id == "def456", "review anchored to the stale session head: " .. tostring(sent.commit_id))
end

pr.stop()
harness.done()
