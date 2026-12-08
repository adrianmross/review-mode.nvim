-- sqlite3 via its CLI: the plugin already does every byte of I/O through
-- spawned tools (git, gh, glab), so persistence does too — no Lua rock, no
-- FFI, and it runs headless in the fixtures. One process per call; a
-- multi-statement string carries a whole transaction.
local util = require("review_mode.util")

local M = {}

function M.available()
  return vim.fn.executable("sqlite3") == 1
end

--- A single-quoted SQL literal; ' is the only escape sqlite needs.
function M.esc(value)
  return "'" .. tostring(value):gsub("'", "''") .. "'"
end

--- Run statements; the return is util.system's (nil + err on failure).
function M.run(path, sql)
  return util.system({ "sqlite3", "-batch", path, sql }, { raw = true })
end

--- SELECT rows as a list of tables via -json; nil + err on failure.
function M.query(path, sql)
  local out, err = util.system({ "sqlite3", "-batch", "-json", path, sql }, { raw = true })
  if not out then
    return nil, err
  end
  local ok, decoded = pcall(vim.json.decode, out)
  if not ok or type(decoded) ~= "table" then
    return nil, "sqlite3 did not answer with json"
  end
  return decoded
end

return M
