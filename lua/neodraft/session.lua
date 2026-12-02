--- Per-buffer draft state.
local backend = require("neodraft.backend")
local config = require("neodraft.config")
local prompt = require("neodraft.prompt")

local M = {}

---@class neodraft.Session
---@field handle table?      backend conversation handle
---@field backend table?
---@field fork table?        { session_id, cwd, context } for drafts opened from Claude Code
---@field proposal table?    { mark, original }
---@field busy boolean
---@field cancel function?
---@field spin table?
---@field keys table?        buffer-local mappings displaced by the review keys

local sessions = {}

function M.get(buf)
  local s = sessions[buf]
  if not s then
    s = { busy = false }
    sessions[buf] = s
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = buf,
      once = true,
      callback = function()
        if s.cancel then
          s.cancel()
        end
        if s.spin then
          s.spin.stop()
        end
        sessions[buf] = nil
      end,
    })
  end
  return s
end

function M.peek(buf)
  return sessions[buf]
end

--- The backend conversation for this buffer, created on first use.
function M.conversation(buf)
  local s = M.get(buf)
  if not s.handle then
    s.backend = backend.get(config.options.backend)
    s.handle = s.backend.start({ system = prompt.system, fork = s.fork })
  end
  return s.backend, s.handle
end

--- Forget the conversation; the next edit starts a fresh one.
function M.reset(buf)
  local s = M.get(buf)
  s.handle, s.backend = nil, nil
end

return M
