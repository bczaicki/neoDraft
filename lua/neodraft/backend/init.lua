--- Backend registry.
---
--- A backend is a table with:
---   start(opts) -> handle
---     opts.system  system prompt
---     opts.fork    optional { session_id, cwd, context } when the draft came
---                  from a Claude Code session
---   send(handle, text, { on_delta = fn(chunk), on_done = fn(err, full_text) })
---     -> cancel()
---     Callbacks run on the main loop. After cancel() neither is called.
local M = {}

local registered = {}

function M.register(name, impl)
  registered[name] = impl
end

function M.get(name)
  if registered[name] then
    return registered[name]
  end
  local ok, impl = pcall(require, "neodraft.backend." .. name)
  if not ok then
    error(("neoDraft: unknown backend %q"):format(tostring(name)))
  end
  return impl
end

return M
