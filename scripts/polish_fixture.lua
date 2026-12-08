-- fixture: gh pr
-- fixture: gh pr REVIEW_MODE_CHANGED_FILES=9
-- fixture: gh pr REVIEW_MODE_CHANGED_FILES=5
-- Small-review-polish behavior: a binary file in the diff never opens first
-- and ]f steps past it, and the forge's file count cross-checks the local
-- diff so a stale base ref warns instead of silently reviewing the wrong set.
local harness = dofile(
  assert(os.getenv("REVIEW_MODE_PLUGIN_ROOT"), "REVIEW_MODE_PLUGIN_ROOT is required") .. "/scripts/lib/prelude.lua"
)

local wait_for = harness.wait_for

local notes = {}
vim.notify = function(msg, level)
  notes[#notes + 1] = { msg = tostring(msg), level = level or vim.log.levels.INFO }
end
local function notified(needle, level)
  for _, note in ipairs(notes) do
    if note.msg:find(needle, 1, true) and (level == nil or note.level == level) then
      return true
    end
  end
  return false
end

vim.fn.system({ "git", "checkout", "-q", "feature" })
assert(vim.v.shell_error == 0, "could not check out the feature branch")

-- a changed file git cannot diff: numstat marks it "-" and the diff lists it
-- first alphabetically, so it is the worst case for "open the first change"
local bin = assert(io.open("aaa.bin", "wb"))
bin:write("a\0b\0c\0")
bin:close()
assert(vim.fn.system({ "git", "add", "aaa.bin" }) and vim.v.shell_error == 0, "git add failed")
assert(vim.fn.system({ "git", "commit", "-qm", "binary" }) and vim.v.shell_error == 0, "git commit failed")

local pr = require("review_mode")
local api = require("review_mode.api")
pr.setup({
  gitsigns = { enabled = false },
  nvim_tree = { enabled = false },
  viewed = { enabled = false },
  comments = { enabled = false },
})

pr.start()
wait_for(function()
  return api.is_active()
end, "the review did not start")

-- the first change to open is the first *text* file: aaa.bin sorts before it
wait_for(function()
  return vim.api.nvim_buf_get_name(0):find("file.txt", 1, true) ~= nil
end, "the first changed file did not open")

-- ]f from file.txt walks the other three text files and wraps straight back
-- to it, never stopping on the binary
local names = {}
for _ = 1, 4 do
  pr.next_file()
  local name = vim.api.nvim_buf_get_name(0):match("([^/]+)$")
  names[#names + 1] = name
  assert(name ~= "aaa.bin", "]f stopped on a binary file")
end
assert(names[4] == "file.txt", "]f did not wrap past the binary to the first file: " .. vim.inspect(names))

-- the forge's file count cross-checks the local diff: a mismatch warns that
-- the base ref is stale; a match (or no count) says nothing
local reported = tonumber(vim.env.REVIEW_MODE_CHANGED_FILES or "")
if reported and reported ~= 5 then
  wait_for(function()
    return notified("base ref may be stale", vim.log.levels.WARN)
  end, "a file-count mismatch did not warn about a stale base")
else
  -- the session settled above: the check ran by the time the first file opened
  assert(not notified("base ref may be stale"), "a matching file count still warned about a stale base")
end

pr.stop()
harness.done()
