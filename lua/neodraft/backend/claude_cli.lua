--- Claude Code CLI backend: one headless `claude -p` process per turn, tied
--- together by a session id so the conversation has memory.
local config = require("neodraft.config")

local M = {}

local function uuid()
  local b = { vim.uv.random(16):byte(1, 16) }
  b[7] = bit.bor(bit.band(b[7], 0x0f), 0x40)
  b[9] = bit.bor(bit.band(b[9], 0x3f), 0x80)
  local hex = {}
  for i, v in ipairs(b) do
    hex[i] = ("%02x"):format(v)
  end
  local s = table.concat(hex)
  return ("%s-%s-%s-%s-%s"):format(s:sub(1, 8), s:sub(9, 12), s:sub(13, 16), s:sub(17, 20), s:sub(21, 32))
end

--- Sessions for ordinary drafts live under their own directory so they don't
--- show up in your projects' `claude --resume` lists.
local function drafts_dir()
  local dir = vim.fn.stdpath("cache") .. "/neodraft/sessions"
  vim.fn.mkdir(dir, "p")
  return dir
end

function M.start(opts)
  local fork = opts.fork
  return {
    system = opts.system,
    fork_from = fork and fork.session_id or nil,
    -- a session can only be resumed from the directory it was created in
    cwd = fork and fork.cwd or drafts_dir(),
    session_id = nil,
    started = false,
  }
end

function M.build_args(h)
  local cfg = config.options.claude
  local args = {
    cfg.cmd,
    "-p",
    "--output-format",
    "stream-json",
    "--verbose",
    "--include-partial-messages",
    "--tools",
    "", -- text only: no file access, no permission prompts
    "--strict-mcp-config", -- no MCP servers
    "--system-prompt",
    h.system,
  }
  if cfg.model then
    vim.list_extend(args, { "--model", cfg.model })
  end
  if h.started then
    vim.list_extend(args, { "--resume", h.session_id })
  elseif h.fork_from then
    vim.list_extend(args, { "--resume", h.fork_from, "--fork-session" })
  else
    h.session_id = uuid()
    vim.list_extend(args, { "--session-id", h.session_id })
  end
  return args
end

function M.send(h, text, cbs)
  local args = M.build_args(h)
  if h.fork_from and not h.started then
    text = require("neodraft.prompt").fork_preface .. "\n\n" .. text
  end
  local pending, result, cancelled = "", nil, false
  local stderr = {}

  local function on_line(line)
    if line == "" then
      return
    end
    local ok, ev = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
    if not ok or type(ev) ~= "table" then
      return
    end
    if ev.type == "stream_event" then
      local e = ev.event
      if e and e.type == "content_block_delta" and e.delta and e.delta.type == "text_delta" then
        local chunk = e.delta.text
        vim.schedule(function()
          if not cancelled and cbs.on_delta then
            cbs.on_delta(chunk)
          end
        end)
      end
    elseif ev.type == "result" then
      result = ev
    end
  end

  local function on_stdout(_, data)
    if not data then
      return
    end
    pending = pending .. data
    while true do
      local nl = pending:find("\n", 1, true)
      if not nl then
        break
      end
      on_line(pending:sub(1, nl - 1))
      pending = pending:sub(nl + 1)
    end
  end

  local ok, proc = pcall(vim.system, args, {
    cwd = h.cwd,
    stdin = text,
    text = true,
    stdout = on_stdout,
    stderr = function(_, data)
      if data then
        stderr[#stderr + 1] = data
      end
    end,
  }, function(out)
    vim.schedule(function()
      if cancelled then
        return
      end
      on_line(pending)
      if result and not result.is_error and type(result.result) == "string" then
        local first = not h.started
        h.session_id = result.session_id or h.session_id
        h.started = true
        if first and h.fork_from and h.session_id then
          require("neodraft.claude_sessions").record_fork(h.session_id)
        end
        cbs.on_done(nil, result.result)
        return
      end
      local msg = result and type(result.result) == "string" and result.result or nil
      if not msg or msg == "" then
        msg = vim.trim(table.concat(stderr))
      end
      if msg == "" then
        msg = ("claude exited with code %d"):format(out.code)
      end
      cbs.on_done(msg)
    end)
  end)

  if not ok then
    vim.schedule(function()
      cbs.on_done(("could not run `%s`: %s"):format(config.options.claude.cmd, tostring(proc)))
    end)
    return function() end
  end

  return function()
    cancelled = true
    proc:kill(15)
  end
end

return M
