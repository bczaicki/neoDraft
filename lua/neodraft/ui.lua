local api = vim.api
local review = require("neodraft.review")

local M = {}

M.spin_ns = api.nvim_create_namespace("neodraft_spinner")

M.list_ns = api.nvim_create_namespace("neodraft_actions")

--- Floating instruction prompt with a list of quick actions under the text
--- field. `cb(text)` gets the typed instruction or the chosen action's
--- prompt, or nil when cancelled.
---@param opts { title: string?, actions: { name: string, prompt: string }[]? }
function M.input(opts, cb)
  local actions = vim.list_slice(opts.actions or {}, 1, 9)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "neodraft-prompt"
  local width = math.min(70, math.max(30, vim.o.columns - 8))
  local text_rows = 2
  local footer = #actions > 0
      and (" <CR> send · 1-%d or <Tab> quick action · <Esc><Esc> cancel "):format(#actions)
    or " <CR> send · <Esc><Esc> cancel "
  local win = api.nvim_open_win(buf, true, {
    relative = "cursor",
    row = 1,
    col = 0,
    width = width,
    height = text_rows + (#actions > 0 and #actions + 1 or 1),
    style = "minimal",
    border = "rounded",
    title = " " .. (opts.title or "neoDraft") .. " ",
    title_pos = "left",
    footer = footer,
    footer_pos = "right",
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true

  local selected = 0

  -- The list is drawn as virtual lines under the last line of text, so it
  -- needs no window of its own and can never be typed into.
  local function draw()
    if not api.nvim_buf_is_valid(buf) then
      return
    end
    api.nvim_buf_clear_namespace(buf, M.list_ns, 0, -1)
    if #actions == 0 then
      return
    end
    local virt = { { { ("─"):rep(width), "NeoDraftHint" } } }
    for i, a in ipairs(actions) do
      local on = i == selected
      virt[#virt + 1] = {
        { (" %d "):format(i), on and "NeoDraftActionSelected" or "NeoDraftActionKey" },
        { a.name .. " ", on and "NeoDraftActionSelected" or "NeoDraftAction" },
      }
    end
    api.nvim_buf_set_extmark(buf, M.list_ns, api.nvim_buf_line_count(buf) - 1, 0, { virt_lines = virt })
  end

  local function typed()
    return vim.trim(table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
  end

  local done = false
  local function finish(text)
    if done then
      return
    end
    done = true
    vim.cmd("stopinsert")
    if api.nvim_win_is_valid(win) then
      api.nvim_win_close(win, true)
    end
    vim.schedule(function()
      cb(text)
    end)
  end
  local function submit()
    local text = typed()
    if text ~= "" then
      finish(text) -- typed text wins over a highlighted action
    elseif selected > 0 then
      finish(actions[selected].prompt)
    else
      finish(nil)
    end
  end
  local function cancel()
    finish(nil)
  end
  local function cycle(step)
    if #actions == 0 then
      return
    end
    if selected == 0 then
      selected = step > 0 and 1 or #actions
    else
      selected = (selected - 1 + step) % #actions + 1
    end
    draw()
  end

  local map = function(mode, lhs, fn)
    vim.keymap.set(mode, lhs, fn, { buffer = buf, nowait = true })
  end
  map({ "i", "n" }, "<CR>", submit)
  map("n", "<Esc>", cancel)
  map("n", "q", cancel)
  map({ "i", "n" }, "<C-c>", cancel)
  map({ "i", "n" }, "<Tab>", function()
    cycle(1)
  end)
  map({ "i", "n" }, "<S-Tab>", function()
    cycle(-1)
  end)
  for i = 1, #actions do
    local digit = tostring(i)
    map({ "i", "n" }, digit, function()
      if typed() == "" then
        finish(actions[i].prompt)
      else
        -- part of an instruction; "i" puts it ahead of anything typed after it
        api.nvim_feedkeys(digit, "ni", false)
      end
    end)
  end
  api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { buffer = buf, callback = draw })
  api.nvim_create_autocmd("WinLeave", { buffer = buf, once = true, callback = cancel })

  draw()
  vim.cmd("startinsert")
end

local frames = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local PREVIEW_LINES = 8

local function wrap(text, width)
  local out = {}
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    local cur, w = "", 0
    for _, tok in ipairs(review.tokenize(line)) do
      local tw = vim.fn.strdisplaywidth(tok)
      if w + tw > width and cur ~= "" then
        out[#out + 1] = cur
        cur, w = "", 0
      end
      if not (cur == "" and tok:match("^%s+$")) then
        cur, w = cur .. tok, w + tw
      end
    end
    out[#out + 1] = cur
  end
  return out
end

--- Progress display while a request is running: the passage is highlighted,
--- and a status line with elapsed time sits next to it, followed by the
--- reply as it streams in.
function M.spinner(buf, mark)
  local frame, stopped, preview = 1, false, nil
  local started = vim.uv.hrtime()
  local text_id, hl_id

  local function draw()
    if stopped or not api.nvim_buf_is_valid(buf) then
      return
    end
    local srow, scol, erow, ecol = review.get_range(buf, mark)
    if not srow then
      return
    end
    hl_id = api.nvim_buf_set_extmark(buf, M.spin_ns, srow, scol, {
      id = hl_id,
      end_row = erow,
      end_col = ecol,
      hl_group = "NeoDraftPending",
    })

    local secs = math.floor((vim.uv.hrtime() - started) / 1e9)
    local label = preview and "writing" or "waiting for the AI"
    local virt = { { { (" %s neoDraft · %s… %ds "):format(frames[frame], label, secs), "NeoDraftStatus" } } }
    if preview then
      local lines = wrap(preview, review.text_width(buf))
      for i = math.max(1, #lines - PREVIEW_LINES + 1), #lines do
        virt[#virt + 1] = { { lines[i] ~= "" and lines[i] or " ", "NeoDraftHint" } }
      end
    end

    -- Below the passage when its end is on screen, otherwise above its start,
    -- so the status is always somewhere you can see it.
    local row, above = erow, false
    local win = vim.fn.bufwinid(buf)
    if win ~= -1 then
      local bottom = api.nvim_win_call(win, function()
        return vim.fn.line("w$")
      end)
      if erow + 1 > bottom then
        row, above = srow, true
      end
    end
    text_id = api.nvim_buf_set_extmark(buf, M.spin_ns, row, 0, {
      id = text_id,
      virt_lines = virt,
      virt_lines_above = above,
    })
    if above and row == 0 and win ~= -1 then
      api.nvim_win_call(win, function()
        if vim.fn.line("w0") == 1 then
          vim.fn.winrestview({ topfill = #virt })
        end
      end)
    end
  end

  local timer = vim.uv.new_timer()
  timer:start(
    100,
    100,
    vim.schedule_wrap(function()
      frame = frame % #frames + 1
      draw()
    end)
  )
  draw() -- on screen before the first tick

  return {
    --- Show the reply received so far.
    preview = function(text)
      preview = text
    end,
    stop = function()
      if stopped then
        return
      end
      stopped = true
      timer:stop()
      timer:close()
      if api.nvim_buf_is_valid(buf) then
        api.nvim_buf_clear_namespace(buf, M.spin_ns, 0, -1)
      end
    end,
  }
end

return M
