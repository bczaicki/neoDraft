local api = vim.api
local config = require("neodraft.config")
local prompt = require("neodraft.prompt")
local review = require("neodraft.review")
local session = require("neodraft.session")
local ui = require("neodraft.ui")

local M = {}

local L = vim.log.levels

local function notify(msg, level)
  vim.notify("neoDraft: " .. msg, level or L.INFO)
end

-- Review keys ---------------------------------------------------------------

local function remove_keys(buf, sess)
  if not sess.keys then
    return
  end
  for _, key in pairs(config.options.review_keys) do
    if key then
      pcall(vim.keymap.del, "n", key, { buffer = buf })
    end
  end
  for _, prev in pairs(sess.keys) do
    pcall(vim.fn.mapset, "n", false, prev)
  end
  sess.keys = nil
end

local function install_keys(buf, sess)
  if sess.keys then
    return
  end
  sess.keys = {}
  for action, key in pairs(config.options.review_keys) do
    if key then
      local prev = vim.fn.maparg(key, "n", false, true)
      if type(prev) == "table" and prev.buffer == 1 then
        sess.keys[key] = prev
      end
      vim.keymap.set("n", key, function()
        if sess.proposal and review.cursor_inside(buf, sess.proposal.mark) then
          vim.schedule(M[action])
          return "<Ignore>"
        end
        return key -- anywhere else the key keeps its normal meaning
      end, { buffer = buf, expr = true, nowait = true, desc = "neoDraft: " .. action .. " proposal" })
    end
  end
end

local function hint()
  local k = config.options.review_keys
  local parts = {}
  for _, item in ipairs({ { "accept", k.accept }, { "reject", k.reject }, { "edit again", k.refine } }) do
    if item[2] then
      parts[#parts + 1] = ("%s %s"):format(item[2], item[1])
    end
  end
  return table.concat(parts, " · ")
end

--- Drop the proposal state (the buffer text is left as it is).
local function close_proposal(buf, sess)
  review.clear(buf)
  remove_keys(buf, sess)
  if sess.proposal then
    review.unmark(buf, sess.proposal.mark)
    sess.proposal = nil
  end
end

-- Request -------------------------------------------------------------------

local function apply(buf, sess, mark, body)
  local new = vim.split(body, "\n", { plain = true })
  local original = sess.proposal and sess.proposal.original or review.get_text(buf, mark)
  if not original then
    notify("the passage being edited no longer exists", L.WARN)
    return
  end
  if table.concat(new, "\n") == table.concat(original, "\n") then
    if sess.proposal then
      review.replace(buf, mark, original)
    end
    sess.proposal = sess.proposal or { mark = mark, original = original }
    close_proposal(buf, sess)
    notify("no changes proposed")
    return
  end
  review.replace(buf, mark, new)
  sess.proposal = { mark = mark, original = original }
  review.render(buf, mark, original, hint())
  install_keys(buf, sess)
  if api.nvim_get_current_buf() == buf then
    local srow, scol = review.get_range(buf, mark)
    api.nvim_win_set_cursor(0, { srow + 1, scol })
  end
end

local function request(buf, sess, mark, instruction, refine, rejected)
  local srow, scol, erow, ecol = review.get_range(buf, mark)
  local last = api.nvim_buf_line_count(buf) - 1
  local last_len = #api.nvim_buf_get_lines(buf, last, last + 1, false)[1]
  local function text(r1, c1, r2, c2)
    return table.concat(api.nvim_buf_get_text(buf, r1, c1, r2, c2, {}), "\n")
  end
  local message = prompt.build({
    before = text(0, 0, srow, scol),
    selection = text(srow, scol, erow, ecol),
    after = text(erow, ecol, last, last_len),
    instruction = instruction,
    refine = refine,
    rejected = rejected,
    filetype = vim.bo[buf].filetype,
  })

  local ok, be, handle = pcall(session.conversation, buf)
  if not ok then
    notify(tostring(be), L.ERROR)
    if not sess.proposal then
      review.unmark(buf, mark)
    end
    return
  end

  sess.busy = true
  sess.spin = ui.spinner(buf, mark)
  local received = ""

  local function settle()
    sess.busy, sess.cancel = false, nil
    if sess.spin then
      sess.spin.stop()
      sess.spin = nil
    end
  end
  local function fail(msg, level)
    notify(msg, level or L.ERROR)
    if not sess.proposal then
      review.unmark(buf, mark)
    end
  end

  sess.cancel = be.send(handle, message, {
    on_delta = function(chunk)
      received = received .. chunk
      if sess.spin then
        -- show the passage being written, without the tags around it
        local shown = received:match("<replacement>\n?(.*)$")
        if shown then
          shown = shown:gsub("\n?</?r?e?p?l?a?c?e?m?e?n?t?>?$", "")
          sess.spin.preview(shown)
        end
      end
    end,
    on_done = function(err, reply)
      settle()
      if not api.nvim_buf_is_valid(buf) then
        return
      end
      if err then
        return fail(err)
      end
      local body, note = prompt.parse(reply)
      if not body then
        return fail(("%s. It said: %s"):format(note, vim.trim(reply or "")), L.WARN)
      end
      apply(buf, sess, mark, body)
      if note then
        notify(note)
      end
    end,
  })
end

-- Public API ----------------------------------------------------------------

local function whole_buffer(buf)
  local last = api.nvim_buf_line_count(buf) - 1
  return { 0, 0, last, #api.nvim_buf_get_lines(buf, last, last + 1, false)[1] }
end

local function describe(r)
  local n = r[3] - r[1] + 1
  return ("edit %d line%s"):format(n, n == 1 and "" or "s")
end

--- Start an edit, or refine the pending proposal.
---@param opts? { range: integer[]?, instruction: string?, title: string? }
---  range is { start_row, start_col, end_row, end_col }, 0-based, end exclusive
function M.edit(opts)
  opts = opts or {}
  local buf = api.nvim_get_current_buf()
  local sess = session.get(buf)
  if sess.busy then
    return notify("a request is already running (:NeoDraft cancel stops it)", L.WARN)
  end

  local refine = sess.proposal ~= nil
  local range, title
  if refine then
    if opts.range then
      return notify("accept or reject the pending proposal first", L.WARN)
    end
    title = "edit proposal again"
  else
    range = opts.range or whole_buffer(buf)
    title = opts.title or (opts.range and describe(range) or "edit whole buffer")
  end

  local function go(instruction)
    if not instruction or not api.nvim_buf_is_valid(buf) or sess.busy then
      return
    end
    local mark = refine and sess.proposal and sess.proposal.mark
    if not mark then
      mark = review.mark(buf, range[1], range[2], range[3], range[4])
    end
    request(buf, sess, mark, instruction, refine)
  end

  if opts.instruction then
    go(opts.instruction)
  else
    ui.input({ title = title, actions = config.options.actions }, go)
  end
end

--- Start an edit on the current visual selection (call from visual mode).
function M.edit_visual(opts)
  local buf = api.nvim_get_current_buf()
  local mode = vim.fn.mode()
  local a, b = vim.fn.getpos("v"), vim.fn.getpos(".")
  local srow, scol, erow, ecol = a[2] - 1, a[3] - 1, b[2] - 1, b[3] - 1
  if srow > erow or (srow == erow and scol > ecol) then
    srow, scol, erow, ecol = erow, ecol, srow, scol
  end
  local sline = api.nvim_buf_get_lines(buf, srow, srow + 1, false)[1] or ""
  local eline = api.nvim_buf_get_lines(buf, erow, erow + 1, false)[1] or ""
  if mode == "V" then
    scol, ecol = 0, #eline
  else
    scol = math.min(scol, #sline)
    ecol = math.min(ecol, #eline)
    if ecol < #eline and vim.o.selection ~= "exclusive" then
      -- the cursor sits on the last selected character; step past it
      ecol = ecol + #vim.fn.strcharpart(eline:sub(ecol + 1), 0, 1)
    end
  end
  api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  M.edit(vim.tbl_extend("force", opts or {}, { range = { srow, scol, erow, ecol } }))
end

function M.accept()
  local buf = api.nvim_get_current_buf()
  local sess = session.peek(buf)
  if not (sess and sess.proposal) then
    return notify("no pending proposal")
  end
  if sess.busy then
    return notify("a request is still running", L.WARN)
  end
  close_proposal(buf, sess)
end

--- Reject the proposal and restore the original. Unless disabled, this goes
--- straight on to asking for a different instruction on the same passage.
---@param opts? { instruction: string?, reprompt: boolean? }
function M.reject(opts)
  opts = opts or {}
  local buf = api.nvim_get_current_buf()
  local sess = session.peek(buf)
  if not (sess and sess.proposal) then
    return notify("no pending proposal")
  end
  if sess.busy then
    return notify("a request is still running", L.WARN)
  end
  local mark = sess.proposal.mark
  review.replace(buf, mark, sess.proposal.original)
  review.clear(buf)
  remove_keys(buf, sess)
  sess.proposal = nil -- the mark stays for the retry

  local reprompt = opts.reprompt
  if reprompt == nil then
    reprompt = config.options.reprompt_on_reject or opts.instruction ~= nil
  end
  if not reprompt then
    return review.unmark(buf, mark)
  end

  local function go(instruction)
    if not instruction or not api.nvim_buf_is_valid(buf) or sess.busy or sess.proposal then
      return review.unmark(buf, mark)
    end
    request(buf, sess, mark, instruction, false, true)
  end
  if opts.instruction then
    go(opts.instruction)
  else
    ui.input({ title = "rejected · what should change instead?", actions = config.options.actions }, go)
  end
end

function M.refine(opts)
  local sess = session.peek(api.nvim_get_current_buf())
  if not (sess and sess.proposal) then
    return notify("no pending proposal")
  end
  M.edit(opts)
end

--- Stop the running request.
function M.cancel()
  local buf = api.nvim_get_current_buf()
  local sess = session.peek(buf)
  if not (sess and sess.busy) then
    return notify("nothing is running")
  end
  if sess.cancel then
    sess.cancel()
  end
  sess.busy, sess.cancel = false, nil
  if sess.spin then
    sess.spin.stop()
    sess.spin = nil
  end
  if not sess.proposal then
    api.nvim_buf_clear_namespace(buf, review.ns, 0, -1)
  end
  notify("cancelled")
end

--- Start a fresh AI conversation for this buffer.
function M.reset()
  local buf = api.nvim_get_current_buf()
  local sess = session.get(buf)
  if sess.busy then
    return notify("a request is still running", L.WARN)
  end
  session.reset(buf)
  notify("conversation reset")
end

--- Copy the buffer to the system clipboard.
function M.yank()
  local text = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  vim.fn.setreg("+", text)
  vim.fn.setreg('"', text)
  notify("draft copied to clipboard")
end

local draft_count = 0

local function open_draft(s, response)
  local buf = api.nvim_create_buf(true, true)
  draft_count = draft_count + 1
  pcall(api.nvim_buf_set_name, buf, ("neodraft://%s/%d"):format(s.id:sub(1, 8), draft_count))
  api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(response.text, "\n", { plain = true }))
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].bufhidden = "hide"
  api.nvim_set_current_buf(buf)
  local cs = require("neodraft.claude_sessions")
  session.get(buf).fork = { session_id = s.id, cwd = s.cwd, context = cs.context(s, 3) }
  if config.options.backend ~= "claude_cli" then
    notify("this backend can't fork the session; it gets the last 3 turns as context instead")
  end
  return buf
end

--- Open a response from one of this directory's Claude Code sessions as a draft.
---@param which? "last"|"all"  "last": newest session, no picker. "all": also pick the response.
function M.from_claude(which)
  local cs = require("neodraft.claude_sessions")
  local cwd = vim.fn.getcwd()
  local sessions = cs.list(cwd)
  if #sessions == 0 then
    return notify("no Claude Code sessions with a response found for " .. cwd, L.WARN)
  end
  local function pick_response(s)
    if which ~= "all" or #s.responses == 1 then
      return open_draft(s, s.responses[#s.responses])
    end
    local items = {}
    for i = #s.responses, 1, -1 do
      items[#items + 1] = s.responses[i]
    end
    vim.ui.select(items, {
      prompt = "Response to edit",
      format_item = function(r)
        return cs.one_line(r.text, 90)
      end,
    }, function(r)
      if r then
        open_draft(s, r)
      end
    end)
  end
  if which == "last" then
    return open_draft(sessions[1], sessions[1].responses[#sessions[1].responses])
  end
  vim.ui.select(sessions, {
    prompt = "Claude Code session",
    format_item = function(s)
      return s.label
    end,
  }, function(s)
    if s then
      pick_response(s)
    end
  end)
end

-- Command -------------------------------------------------------------------

local subcommands = {
  accept = function()
    M.accept()
  end,
  reject = function()
    M.reject()
  end,
  cancel = function()
    M.cancel()
  end,
  reset = function()
    M.reset()
  end,
  yank = function()
    M.yank()
  end,
  claude = function(rest)
    M.from_claude(rest ~= "" and rest or nil)
  end,
}

function M.command(cmd)
  local args = vim.trim(cmd.args or "")
  local sub, rest = args:match("^(%S+)%s*(.*)$")
  -- a bare subcommand; anything longer ("reset the tone") is an instruction
  if sub and subcommands[sub] and (rest == "" or sub == "claude") then
    return subcommands[sub](rest)
  end
  local opts = { instruction = args ~= "" and args or nil }
  for _, a in ipairs(config.options.actions) do
    if a.name:lower() == args:lower() then
      opts.instruction = a.prompt -- `:NeoDraft shorten` runs the quick action
    end
  end
  if cmd.range and cmd.range > 0 then
    local buf = api.nvim_get_current_buf()
    local l2 = api.nvim_buf_get_lines(buf, cmd.line2 - 1, cmd.line2, false)[1] or ""
    opts.range = { cmd.line1 - 1, 0, cmd.line2 - 1, #l2 }
  end
  M.edit(opts)
end

function M.complete(lead, line)
  if line:match("^%s*%S*NeoDraft%s+%S*$") then
    local names = { "accept", "cancel", "claude", "reject", "reset", "yank" }
    for _, a in ipairs(config.options.actions) do
      if not a.name:find("%s") then
        names[#names + 1] = a.name:lower()
      end
    end
    return vim.tbl_filter(function(s)
      return s:find(lead, 1, true) == 1
    end, names)
  end
  if line:match("NeoDraft%s+claude%s+%S*$") then
    return vim.tbl_filter(function(s)
      return s:find(lead, 1, true) == 1
    end, { "all", "last" })
  end
  return {}
end

function M.setup(opts)
  config.setup(opts)
  review.set_highlights()
  local key = config.options.keys.edit
  if key then
    vim.keymap.set("n", key, function()
      M.edit()
    end, { desc = "neoDraft: edit buffer / refine proposal" })
    vim.keymap.set("x", key, function()
      M.edit_visual()
    end, { desc = "neoDraft: edit selection" })
  end
end

return M
