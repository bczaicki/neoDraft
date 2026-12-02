--- Range tracking and the inline diff.
---
--- The passage being edited is one extmark with an end position. A proposal
--- is rendered by putting the new text in the buffer and drawing the old text
--- as virtual lines above the lines that changed.
local api = vim.api

local M = {}

M.ns = api.nvim_create_namespace("neodraft_range")
M.deco = api.nvim_create_namespace("neodraft_deco")

function M.set_highlights()
  local function link(name, target)
    api.nvim_set_hl(0, name, { link = target, default = true })
  end
  link("NeoDraftAdd", "DiffAdd")
  link("NeoDraftDelete", "DiffDelete")
  link("NeoDraftContext", "Comment")
  link("NeoDraftHint", "Comment")
  link("NeoDraftPending", "Visual")
  link("NeoDraftStatus", "DiagnosticVirtualTextInfo")
  link("NeoDraftAction", "NormalFloat")
  link("NeoDraftActionKey", "Special")
  link("NeoDraftActionSelected", "PmenuSel")
end

function M.mark(buf, srow, scol, erow, ecol, id)
  return api.nvim_buf_set_extmark(buf, M.ns, srow, scol, {
    id = id,
    end_row = erow,
    end_col = ecol,
    right_gravity = false,
    end_right_gravity = true,
  })
end

function M.unmark(buf, id)
  if api.nvim_buf_is_valid(buf) then
    pcall(api.nvim_buf_del_extmark, buf, M.ns, id)
  end
end

--- @return integer? srow, integer? scol, integer? erow, integer? ecol  (0-based, end exclusive)
function M.get_range(buf, id)
  local m = api.nvim_buf_get_extmark_by_id(buf, M.ns, id, { details = true })
  if #m == 0 then
    return nil
  end
  local srow, scol, erow, ecol = m[1], m[2], m[3].end_row or m[1], m[3].end_col or m[2]
  if erow < srow or (erow == srow and ecol < scol) then
    erow, ecol = srow, scol
  end
  return srow, scol, erow, ecol
end

function M.get_text(buf, id)
  local srow, scol, erow, ecol = M.get_range(buf, id)
  if not srow then
    return nil
  end
  return api.nvim_buf_get_text(buf, srow, scol, erow, ecol, {})
end

--- Replace the marked passage and keep the mark on exactly the new text.
function M.replace(buf, id, lines)
  local srow, scol, erow, ecol = M.get_range(buf, id)
  if not srow then
    return false
  end
  api.nvim_buf_set_text(buf, srow, scol, erow, ecol, lines)
  local nrow = srow + #lines - 1
  local ncol = (#lines == 1 and scol or 0) + #lines[#lines]
  M.mark(buf, srow, scol, nrow, ncol, id)
  return true
end

local function join(t)
  return #t == 0 and "" or (table.concat(t, "\n") .. "\n")
end

--- Split into alternating runs of whitespace and non-whitespace.
function M.tokenize(s)
  local t, i = {}, 1
  while i <= #s do
    local a, b = s:find("^%s+", i)
    if not a then
      a, b = s:find("^%S+", i)
    end
    t[#t + 1] = s:sub(a, b)
    i = b + 1
  end
  return t
end

--- Word-level diff of one line pair.
--- @return table old_chunks  virt-text chunks for the old line
--- @return table new_spans   list of { start_byte, end_byte } changed in the new line
function M.word_diff(old, new)
  local ot, nt = M.tokenize(old), M.tokenize(new)
  local odel, nadd = {}, {}
  for _, h in ipairs(vim.diff(join(ot), join(nt), { result_type = "indices" })) do
    for i = h[1], h[1] + h[2] - 1 do
      odel[i] = true
    end
    for i = h[3], h[3] + h[4] - 1 do
      nadd[i] = true
    end
  end
  local chunks = {}
  for i, tok in ipairs(ot) do
    chunks[i] = { tok, odel[i] and "NeoDraftDelete" or "NeoDraftContext" }
  end
  local spans, col = {}, 0
  for i, tok in ipairs(nt) do
    if nadd[i] then
      local last = spans[#spans]
      if last and last[2] == col then
        last[2] = col + #tok
      else
        spans[#spans + 1] = { col, col + #tok }
      end
    end
    col = col + #tok
  end
  return chunks, spans
end

--- Virtual lines don't wrap, so long prose lines are wrapped by hand.
local function wrap_chunks(chunks, width)
  local lines, cur, w = {}, {}, 0
  for _, c in ipairs(chunks) do
    local cw = vim.fn.strdisplaywidth(c[1])
    if w + cw > width and #cur > 0 then
      lines[#lines + 1] = cur
      cur, w = {}, 0
    end
    if not (#cur == 0 and #lines > 0 and c[1]:match("^%s+$")) then
      cur[#cur + 1] = c
      w = w + cw
    end
  end
  if #cur > 0 or #lines == 0 then
    lines[#lines + 1] = #cur > 0 and cur or { { " ", "NeoDraftDelete" } }
  end
  return lines
end

function M.text_width(buf)
  local win = vim.fn.bufwinid(buf)
  if win == -1 then
    return 80
  end
  local info = vim.fn.getwininfo(win)[1]
  return math.max(20, api.nvim_win_get_width(win) - (info and info.textoff or 0) - 1)
end

function M.clear(buf)
  if api.nvim_buf_is_valid(buf) then
    api.nvim_buf_clear_namespace(buf, M.deco, 0, -1)
  end
end

--- Draw the diff between `original` (lines) and the text now under the mark.
function M.render(buf, id, original, hint)
  M.clear(buf)
  local srow, scol, erow, ecol = M.get_range(buf, id)
  if not srow then
    return
  end
  local new = api.nvim_buf_get_text(buf, srow, scol, erow, ecol, {})
  local width = M.text_width(buf)
  local top_fill = 0

  local function base(j) -- byte column where line j of the passage starts
    return j == 1 and scol or 0
  end

  for _, h in ipairs(vim.diff(join(original), join(new), { result_type = "indices" })) do
    local sa, ca, sb, cb = h[1], h[2], h[3], h[4]
    local virt = {}
    for i = 0, ca - 1 do
      local chunks
      if ca == cb then
        local spans
        chunks, spans = M.word_diff(original[sa + i], new[sb + i])
        local row, b = srow + sb + i - 1, base(sb + i)
        for _, s in ipairs(spans) do
          api.nvim_buf_set_extmark(buf, M.deco, row, b + s[1], { end_col = b + s[2], hl_group = "NeoDraftAdd" })
        end
      else
        chunks = {}
        for k, tok in ipairs(M.tokenize(original[sa + i])) do
          chunks[k] = { tok, "NeoDraftDelete" }
        end
      end
      vim.list_extend(virt, wrap_chunks(chunks, width))
    end
    if ca ~= cb then
      for i = 0, cb - 1 do
        local j = sb + i
        local row = srow + j - 1
        local s = base(j)
        local e = s + #new[j]
        if e > s then
          api.nvim_buf_set_extmark(buf, M.deco, row, s, { end_col = e, hl_group = "NeoDraftAdd" })
        end
      end
    end
    if #virt > 0 then
      local row, above = srow + sb - 1, true
      if cb == 0 then
        row = srow + sb -- deletion: sb is the line before it
        if row > erow then
          row, above = erow, false
        end
      end
      api.nvim_buf_set_extmark(buf, M.deco, row, 0, { virt_lines = virt, virt_lines_above = above })
      if row == 0 and above then
        top_fill = top_fill + #virt
      end
    end
  end

  if hint and hint ~= "" then
    api.nvim_buf_set_extmark(buf, M.deco, erow, 0, {
      virt_text = { { "  " .. hint, "NeoDraftHint" } },
      virt_text_pos = "eol",
    })
  end

  -- Virtual lines above the first buffer line are hidden until the window
  -- is told to show filler rows there.
  if top_fill > 0 then
    local win = vim.fn.bufwinid(buf)
    if win ~= -1 then
      api.nvim_win_call(win, function()
        if vim.fn.line("w0") == 1 then
          vim.fn.winrestview({ topfill = top_fill })
        end
      end)
    end
  end
end

--- Is the cursor on one of the passage's lines?
function M.cursor_inside(buf, id)
  if api.nvim_get_current_buf() ~= buf then
    return false
  end
  local srow, _, erow = M.get_range(buf, id)
  if not srow then
    return false
  end
  local row = api.nvim_win_get_cursor(0)[1] - 1
  return row >= srow and row <= erow
end

return M
