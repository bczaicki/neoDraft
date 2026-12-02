--- Anthropic Messages API backend, streamed over curl.
---
--- Each request is a single user message. Earlier turns of the draft are
--- included as a plain-text log inside it, so there is no assistant history
--- to replay.
local config = require("neodraft.config")

local M = {}

local API_VERSION = "2026-10-21"
local FALLBACK_BETA = "server-side-fallback-2026-07-01"

function M.start(opts)
  return {
    system = opts.system,
    context = opts.fork and opts.fork.context or nil,
    turns = {},
  }
end

--- @return string? header line, string? error
local function auth_header()
  local cfg = config.options.anthropic
  local key = vim.env[cfg.api_key_env]
  if key and key ~= "" then
    return "x-api-key: " .. key
  end
  local token = vim.env.ANTHROPIC_AUTH_TOKEN
  if token and token ~= "" then
    return "Authorization: Bearer " .. token
  end
  if vim.fn.executable("ant") == 1 then
    local out = vim.system({ "ant", "auth", "print-credentials", "--access-token" }, { text = true }):wait()
    local t = vim.trim(out.stdout or "")
    if out.code == 0 and t ~= "" then
      return "Authorization: Bearer " .. t
    end
  end
  return nil, ("no credentials: set $%s (or run `ant auth login`)"):format(cfg.api_key_env)
end

function M.compose(h, text)
  local parts = {}
  if h.context then
    parts[#parts + 1] = "<conversation_context>\nThe draft comes from this earlier conversation.\n\n"
      .. h.context
      .. "\n</conversation_context>"
  end
  if #h.turns > 0 then
    local log = {}
    for i, t in ipairs(h.turns) do
      log[#log + 1] = ("<turn n=\"%d\">\n<request>\n%s\n</request>\n<your_reply>\n%s\n</your_reply>\n</turn>"):format(
        i,
        t.user,
        t.assistant
      )
    end
    parts[#parts + 1] = "<earlier_turns>\nEarlier requests on this draft and what you replied.\n\n"
      .. table.concat(log, "\n")
      .. "\n</earlier_turns>"
  end
  parts[#parts + 1] = text
  return table.concat(parts, "\n\n")
end

function M.build_body(h, text)
  local cfg = config.options.anthropic
  local body = {
    model = cfg.model,
    max_tokens = cfg.max_tokens,
    stream = true,
    system = h.system,
    messages = { { role = "user", content = M.compose(h, text) } },
  }
  if cfg.effort then
    body.output_config = { effort = cfg.effort }
  end
  if cfg.fallbacks then
    body.fallbacks = "default"
  end
  return body
end

--- Stream parser, separate from the process so it can be tested.
function M.new_parser(on_delta)
  local p = { text = {}, raw = {}, stop_reason = nil, err = nil, pending = "" }

  local function on_line(line)
    line = line:gsub("\r$", "")
    local data = line:match("^data:%s?(.*)$")
    if not data then
      if line ~= "" and not line:match("^event:") and not line:match("^:") then
        p.raw[#p.raw + 1] = line -- a non-stream body, i.e. an HTTP error
      end
      return
    end
    local ok, ev = pcall(vim.json.decode, data, { luanil = { object = true, array = true } })
    if not ok or type(ev) ~= "table" then
      return
    end
    if ev.type == "content_block_delta" and ev.delta and ev.delta.type == "text_delta" then
      p.text[#p.text + 1] = ev.delta.text
      if on_delta then
        on_delta(ev.delta.text)
      end
    elseif ev.type == "message_delta" and ev.delta and ev.delta.stop_reason then
      p.stop_reason = ev.delta.stop_reason
    elseif ev.type == "error" and ev.error then
      p.err = ("%s: %s"):format(ev.error.type or "error", ev.error.message or "")
    end
  end

  function p.feed(chunk)
    p.pending = p.pending .. chunk
    while true do
      local nl = p.pending:find("\n", 1, true)
      if not nl then
        break
      end
      on_line(p.pending:sub(1, nl - 1))
      p.pending = p.pending:sub(nl + 1)
    end
  end

  --- @return string? err, string? text
  function p.finish()
    if p.pending ~= "" then
      on_line(p.pending)
      p.pending = ""
    end
    if p.err then
      return p.err
    end
    if #p.raw > 0 then
      local raw = table.concat(p.raw, "\n")
      local ok, body = pcall(vim.json.decode, raw, { luanil = { object = true, array = true } })
      if ok and type(body) == "table" and body.error then
        return ("%s: %s"):format(body.error.type or "error", body.error.message or "")
      end
      return raw
    end
    if p.stop_reason == "refusal" then
      return "the model declined this request"
    end
    local text = table.concat(p.text)
    if p.stop_reason == "max_tokens" then
      return "the reply hit max_tokens and was cut off"
    end
    if text == "" then
      return "empty reply"
    end
    return nil, text
  end

  return p
end

local function curl_quote(s)
  return '"' .. s:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

function M.send(h, text, cbs)
  local cfg = config.options.anthropic
  local auth, auth_err = auth_header()
  if not auth then
    vim.schedule(function()
      cbs.on_done(auth_err)
    end)
    return function() end
  end

  -- The request body goes through a temp file; the credential goes to curl
  -- on stdin so it never appears in the process list or on disk.
  local body_file = vim.fn.tempname()
  local fd = assert(io.open(body_file, "w"))
  fd:write(vim.json.encode(M.build_body(h, text)))
  fd:close()

  local conf = {
    "url = " .. curl_quote(cfg.base_url .. "/v1/messages"),
    "header = " .. curl_quote("anthropic-version: " .. API_VERSION),
    "header = " .. curl_quote("content-type: application/json"),
    "header = " .. curl_quote(auth),
  }
  if cfg.fallbacks then
    conf[#conf + 1] = "header = " .. curl_quote("anthropic-beta: " .. FALLBACK_BETA)
  end

  local cancelled = false
  local stderr = {}
  local parser = M.new_parser(function(chunk)
    vim.schedule(function()
      if not cancelled and cbs.on_delta then
        cbs.on_delta(chunk)
      end
    end)
  end)

  local ok, proc = pcall(vim.system, { "curl", "-sS", "-N", "-K", "-", "--data-binary", "@" .. body_file }, {
    stdin = table.concat(conf, "\n") .. "\n",
    text = true,
    stdout = function(_, data)
      if data then
        parser.feed(data)
      end
    end,
    stderr = function(_, data)
      if data then
        stderr[#stderr + 1] = data
      end
    end,
  }, function(out)
    vim.schedule(function()
      os.remove(body_file)
      if cancelled then
        return
      end
      if out.code ~= 0 then
        local msg = vim.trim(table.concat(stderr))
        cbs.on_done(msg ~= "" and msg or ("curl exited with code %d"):format(out.code))
        return
      end
      local err, reply = parser.finish()
      if err then
        cbs.on_done(err)
        return
      end
      h.turns[#h.turns + 1] = { user = text, assistant = reply }
      cbs.on_done(nil, reply)
    end)
  end)

  if not ok then
    os.remove(body_file)
    vim.schedule(function()
      cbs.on_done("could not run curl: " .. tostring(proc))
    end)
    return function() end
  end

  return function()
    cancelled = true
    proc:kill(15)
  end
end

return M
