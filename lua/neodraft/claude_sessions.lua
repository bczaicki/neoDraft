--- Reading Claude Code's session transcripts.
---
--- The transcript format is internal to Claude Code and can change between
--- versions, so everything here skips what it doesn't recognise.
local config = require("neodraft.config")

local M = {}

local function claude_dir()
  local d = vim.env.CLAUDE_CONFIG_DIR
  return (d and d ~= "") and d or (vim.env.HOME .. "/.claude")
end

--- Claude Code names a project's folder after its path, with every
--- non-alphanumeric character turned into "-".
function M.project_dir(cwd)
  return claude_dir() .. "/projects/" .. (cwd:gsub("[^%w]", "-"))
end

-- Forked sessions created by neoDraft, kept out of the picker --------------

local function forks_file()
  return vim.fn.stdpath("state") .. "/neodraft/forks.json"
end

local function read_forks()
  local fd = io.open(forks_file(), "r")
  if not fd then
    return {}
  end
  local ok, data = pcall(vim.json.decode, fd:read("*a"))
  fd:close()
  return (ok and type(data) == "table") and data or {}
end

function M.record_fork(id)
  local forks = read_forks()
  forks[id] = os.time()
  vim.fn.mkdir(vim.fn.fnamemodify(forks_file(), ":h"), "p")
  local fd = io.open(forks_file(), "w")
  if fd then
    fd:write(vim.json.encode(forks))
    fd:close()
  end
end

-- Parsing ------------------------------------------------------------------

local function user_text(content)
  if type(content) == "string" then
    return content
  end
  if type(content) ~= "table" then
    return nil
  end
  local parts = {}
  for _, b in ipairs(content) do
    if type(b) == "table" and b.type == "text" and type(b.text) == "string" then
      parts[#parts + 1] = b.text
    end
  end
  return #parts > 0 and table.concat(parts, "\n") or nil
end

--- The reply a turn ended with: the text after its last tool call, or
--- failing that the last text it produced.
local function final_text(blocks)
  local tail, last = {}, nil
  for _, b in ipairs(blocks) do
    if b.tool then
      tail = {}
    else
      tail[#tail + 1] = b.text
      last = b.text
    end
  end
  if #tail > 0 then
    return table.concat(tail, "\n\n")
  end
  return last
end

--- @return { cwd: string?, last_prompt: string?, responses: { prompt: string, text: string }[] }
function M.parse(path)
  local out = { responses = {} }
  local fd = io.open(path, "r")
  if not fd then
    return out
  end
  local turns, cur = {}, nil
  for line in fd:lines() do
    -- cheap filter before decoding; transcripts can be large
    if
      line:find('"type":"assistant"', 1, true)
      or line:find('"type":"user"', 1, true)
      or line:find('"type":"last-prompt"', 1, true)
    then
      local ok, ev = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
      if ok and type(ev) == "table" then
        out.cwd = out.cwd or ev.cwd
        if ev.type == "last-prompt" then
          out.last_prompt = ev.lastPrompt or out.last_prompt
        elseif not ev.isSidechain and type(ev.message) == "table" then
          if ev.type == "user" and not ev.isMeta then
            local text = user_text(ev.message.content)
            if text then -- entries that only carry tool results continue the turn
              cur = { prompt = text, blocks = {} }
              turns[#turns + 1] = cur
            end
          elseif ev.type == "assistant" and type(ev.message.content) == "table" then
            if not cur then
              cur = { prompt = "", blocks = {} }
              turns[#turns + 1] = cur
            end
            for _, b in ipairs(ev.message.content) do
              if type(b) == "table" then
                if b.type == "text" and type(b.text) == "string" and vim.trim(b.text) ~= "" then
                  cur.blocks[#cur.blocks + 1] = { text = b.text }
                elseif b.type == "tool_use" then
                  cur.blocks[#cur.blocks + 1] = { tool = true }
                end
              end
            end
          end
        end
      end
    end
  end
  fd:close()
  for _, t in ipairs(turns) do
    local text = final_text(t.blocks)
    if text then
      out.responses[#out.responses + 1] = { prompt = t.prompt, text = text }
    end
  end
  return out
end

local function one_line(s, max)
  s = vim.trim((s or ""):gsub("%s+", " "))
  if vim.fn.strchars(s) > max then
    s = vim.fn.strcharpart(s, 0, max - 1) .. "…"
  end
  return s
end
M.one_line = one_line

--- Recent sessions for a directory, newest first, each with at least one response.
function M.list(cwd)
  local seen, dirs = {}, {}
  for _, d in ipairs({ cwd, vim.uv.fs_realpath(cwd) }) do
    if d and not seen[d] then
      seen[d] = true
      dirs[#dirs + 1] = d
    end
  end
  local files = {}
  for _, d in ipairs(dirs) do
    for _, f in ipairs(vim.fn.glob(M.project_dir(d) .. "/*.jsonl", true, true)) do
      local st = vim.uv.fs_stat(f)
      if st then
        files[#files + 1] = { path = f, mtime = st.mtime.sec, cwd = d }
      end
    end
  end
  table.sort(files, function(a, b)
    return a.mtime > b.mtime
  end)

  local forks, sessions = read_forks(), {}
  for _, f in ipairs(files) do
    if #sessions >= config.options.claude.sessions_limit then
      break
    end
    local id = vim.fn.fnamemodify(f.path, ":t:r")
    if not forks[id] then
      local parsed = M.parse(f.path)
      if #parsed.responses > 0 then
        local topic = parsed.last_prompt or parsed.responses[#parsed.responses].prompt
        sessions[#sessions + 1] = {
          id = id,
          path = f.path,
          cwd = (parsed.cwd and vim.fn.isdirectory(parsed.cwd) == 1) and parsed.cwd or f.cwd,
          mtime = f.mtime,
          responses = parsed.responses,
          label = ("%s  %s"):format(os.date("%b %d %H:%M", f.mtime), one_line(topic, 70)),
        }
      end
    end
  end
  return sessions
end

--- Plain-text rendering of a session's last turns, for backends that
--- cannot fork the real session.
function M.context(session, n)
  local parts, r = {}, session.responses
  for i = math.max(1, #r - (n or 3) + 1), #r do
    parts[#parts + 1] = ("User:\n%s\n\nAssistant:\n%s"):format(r[i].prompt, r[i].text)
  end
  return table.concat(parts, "\n\n---\n\n")
end

return M
