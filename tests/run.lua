-- Run with: nvim --headless -u NONE -l tests/run.lua
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.runtimepath:prepend(root)
vim.o.swapfile = false

local api = vim.api
local passed, failed = 0, {}

local function it(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
  else
    failed[#failed + 1] = name .. "\n" .. err
  end
end

local function eq(expected, actual, what)
  if not vim.deep_equal(expected, actual) then
    error(("%s\n  expected: %s\n  actual:   %s"):format(what or "values differ", vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

local function ok(v, what)
  if not v then
    error(what or "expected a truthy value", 2)
  end
end

-- Fake backend --------------------------------------------------------------

local fake = { replies = {}, sent = {}, started = {} }
function fake.start(opts)
  fake.started[#fake.started + 1] = opts
  return {}
end
function fake.send(_, text, cbs)
  fake.sent[#fake.sent + 1] = text
  local r = table.remove(fake.replies, 1)
  vim.schedule(function()
    cbs.on_delta("x")
    if type(r) == "table" then
      cbs.on_done(r.err)
    else
      cbs.on_done(nil, r)
    end
  end)
  return function() end
end
require("neodraft.backend").register("fake", fake)

local neodraft = require("neodraft")
local review = require("neodraft.review")
local session = require("neodraft.session")
local prompt = require("neodraft.prompt")
neodraft.setup({ backend = "fake", keys = { edit = false }, reprompt_on_reject = false })

local notes = {}
vim.notify = function(msg)
  notes[#notes + 1] = msg
end

local function fresh(lines)
  local buf = api.nvim_create_buf(true, false)
  api.nvim_set_current_buf(buf)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  fake.replies, fake.sent, notes = {}, {}, {}
  return buf
end

local function lines(buf)
  return api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function settle(buf)
  ok(vim.wait(2000, function()
    return not session.get(buf).busy
  end, 5), "request did not finish")
end

local function edit(buf, range, instruction, reply)
  fake.replies[#fake.replies + 1] = reply
  neodraft.edit({ range = range, instruction = instruction })
  settle(buf)
end

local function keys(s)
  api.nvim_feedkeys(vim.keycode(s), "mx", false)
  vim.wait(50, function()
    return false
  end, 5)
end

local function marks(buf)
  return #api.nvim_buf_get_extmarks(buf, review.ns, 0, -1, {}) + #api.nvim_buf_get_extmarks(buf, review.deco, 0, -1, {})
end

-- prompt --------------------------------------------------------------------

it("parse: inline tags", function()
  eq("hello", (prompt.parse("<replacement>hello</replacement>")))
end)

it("parse: tags on their own lines, with a note", function()
  local body, note = prompt.parse("Kept the list.\n<replacement>\nline one\n\nline two\n</replacement>\n")
  eq("line one\n\nline two", body)
  eq("Kept the list.", note)
end)

it("parse: keeps blank lines the passage really has", function()
  eq("\na\n", (prompt.parse("<replacement>\n\na\n\n</replacement>")))
end)

it("parse: empty replacement deletes", function()
  eq("", (prompt.parse("<replacement></replacement>")))
end)

it("parse: missing or unclosed tag is an error", function()
  local body, err = prompt.parse("Sure, here you go: hello")
  eq(nil, body)
  ok(err:find("no <replacement>", 1, true))
  body = prompt.parse("<replacement>half")
  eq(nil, body)
end)

it("build: marks the selection inside the document", function()
  local msg = prompt.build({ before = "a ", selection = "b", after = " c", instruction = "do it", refine = true })
  ok(msg:find("a <selection>b</selection> c", 1, true))
  ok(msg:find("<instruction>\ndo it\n</instruction>", 1, true))
  ok(msg:find("proposed last turn", 1, true))
end)

-- review --------------------------------------------------------------------

it("range follows edits made elsewhere in the buffer", function()
  local buf = fresh({ "one", "two three four", "five" })
  local id = review.mark(buf, 1, 4, 1, 9)
  api.nvim_buf_set_lines(buf, 0, 0, false, { "new first", "new second" })
  api.nvim_buf_set_text(buf, 3, 0, 3, 0, { ">> " })
  eq({ "three" }, review.get_text(buf, id))
  api.nvim_buf_set_lines(buf, 4, 5, false, {})
  eq({ "three" }, review.get_text(buf, id))
end)

it("replace keeps the mark on exactly the new text", function()
  local buf = fresh({ "ab CD ef" })
  local id = review.mark(buf, 0, 3, 0, 5)
  review.replace(buf, id, { "X", "YY", "Z" })
  eq({ "ab X", "YY", "Z ef" }, lines(buf))
  eq({ "X", "YY", "Z" }, review.get_text(buf, id))
  review.replace(buf, id, { "" })
  eq({ "ab  ef" }, lines(buf))
  eq({ "" }, review.get_text(buf, id))
  review.replace(buf, id, { "CD" })
  eq({ "ab CD ef" }, lines(buf))
end)

it("word_diff marks only the changed words", function()
  local chunks, spans = review.word_diff("the lazy dog sleeps", "the sleepy dog sleeps today")
  local deleted = {}
  for _, c in ipairs(chunks) do
    if c[2] == "NeoDraftDelete" then
      deleted[#deleted + 1] = c[1]
    end
  end
  eq({ "lazy" }, deleted)
  local new = "the sleepy dog sleeps today"
  local added = {}
  for _, s in ipairs(spans) do
    added[#added + 1] = new:sub(s[1] + 1, s[2])
  end
  eq({ "sleepy", " today" }, added)
end)

-- the edit loop ---------------------------------------------------------------

it("mid-line edit: proposal lands in place, accept keeps it", function()
  local buf = fresh({ "The quick brown fox", "jumps over the lazy dog." })
  edit(buf, { 1, 15, 1, 23 }, "one word", "<replacement>sloth</replacement>")
  eq({ "The quick brown fox", "jumps over the sloth." }, lines(buf))
  ok(session.get(buf).proposal, "proposal should be pending")
  ok(marks(buf) > 0, "diff should be drawn")
  ok(fake.sent[1]:find("jumps over the <selection>lazy dog</selection>.", 1, true), "selection sent in context")
  neodraft.accept()
  eq({ "The quick brown fox", "jumps over the sloth." }, lines(buf))
  eq(0, marks(buf))
  eq(nil, session.get(buf).proposal)
end)

it("reject restores the original exactly", function()
  local original = { "# Title", "", "First paragraph here.", "Second line of it.", "", "tail" }
  local buf = fresh(original)
  edit(buf, { 2, 0, 3, 18 }, "merge", "<replacement>\nOne merged paragraph.\n</replacement>")
  eq({ "# Title", "", "One merged paragraph.", "", "tail" }, lines(buf))
  neodraft.reject()
  eq(original, lines(buf))
  eq(0, marks(buf))
end)

it("multi-line growth and a mid-line start", function()
  local original = { "keep START old", "old tail END keep" }
  local buf = fresh(original)
  edit(buf, { 0, 5, 1, 12 }, "expand", "<replacement>a\nb\nc\nd</replacement>")
  eq({ "keep a", "b", "c", "d keep" }, lines(buf))
  neodraft.reject()
  eq(original, lines(buf))
end)

it("refine sends the current proposal and keeps the first original as the base", function()
  local original = { "Some rather long-winded sentence that goes on." }
  local buf = fresh(original)
  edit(buf, { 0, 0, 0, #original[1] }, "shorter", "<replacement>A long sentence.</replacement>")
  fake.replies[1] = "<replacement>Long.</replacement>"
  neodraft.edit({ instruction = "even shorter" })
  settle(buf)
  eq({ "Long." }, lines(buf))
  ok(fake.sent[2]:find("<selection>A long sentence.</selection>", 1, true), "refine sends the proposal")
  ok(fake.sent[2]:find("proposed last turn", 1, true))
  eq(original, session.get(buf).proposal.original)
  neodraft.reject()
  eq(original, lines(buf))
end)

it("one conversation per buffer across turns", function()
  fake.started = {}
  local buf = fresh({ "alpha", "beta" })
  edit(buf, { 0, 0, 0, 5 }, "x", "<replacement>ALPHA</replacement>")
  neodraft.accept()
  edit(buf, { 1, 0, 1, 4 }, "y", "<replacement>BETA</replacement>")
  neodraft.accept()
  eq(1, #fake.started)
  eq({ "ALPHA", "BETA" }, lines(buf))
end)

it("edits made while the request runs don't move the target", function()
  local buf = fresh({ "one", "TARGET", "three" })
  fake.replies[1] = "<replacement>done</replacement>"
  neodraft.edit({ range = { 1, 0, 1, 6 }, instruction = "x" })
  api.nvim_buf_set_lines(buf, 0, 0, false, { "inserted above" })
  settle(buf)
  eq({ "inserted above", "one", "done", "three" }, lines(buf))
  neodraft.reject()
  eq({ "inserted above", "one", "TARGET", "three" }, lines(buf))
end)

it("a reply with no replacement changes nothing", function()
  local buf = fresh({ "untouched" })
  edit(buf, { 0, 0, 0, 9 }, "x", "I'd rather chat about it.")
  eq({ "untouched" }, lines(buf))
  eq(nil, session.get(buf).proposal)
  eq(0, marks(buf))
  ok(notes[#notes]:find("no <replacement>", 1, true))
end)

it("a backend error changes nothing and is reported", function()
  local buf = fresh({ "untouched" })
  edit(buf, { 0, 0, 0, 9 }, "x", { err = "rate limited" })
  eq({ "untouched" }, lines(buf))
  eq(0, marks(buf))
  ok(notes[#notes]:find("rate limited", 1, true))
end)

it("an identical replacement leaves no proposal behind", function()
  local buf = fresh({ "same" })
  edit(buf, { 0, 0, 0, 4 }, "x", "<replacement>same</replacement>")
  eq(nil, session.get(buf).proposal)
  eq(0, marks(buf))
  eq("", vim.fn.maparg("a", "n"))
end)

it("a failed refine keeps the pending proposal", function()
  local buf = fresh({ "first" })
  edit(buf, { 0, 0, 0, 5 }, "x", "<replacement>second</replacement>")
  fake.replies[1] = { err = "boom" }
  neodraft.edit({ instruction = "again" })
  settle(buf)
  eq({ "second" }, lines(buf))
  ok(session.get(buf).proposal)
  neodraft.reject()
  eq({ "first" }, lines(buf))
end)

it("a new range is refused while a proposal is pending", function()
  local buf = fresh({ "first", "other" })
  edit(buf, { 0, 0, 0, 5 }, "x", "<replacement>second</replacement>")
  neodraft.edit({ range = { 1, 0, 1, 5 }, instruction = "y" })
  eq(1, #fake.sent)
  neodraft.accept()
end)

it("reject can go straight to another attempt on the original", function()
  local buf = fresh({ "keep", "original text", "keep" })
  edit(buf, { 1, 0, 1, 13 }, "x", "<replacement>first try</replacement>")
  fake.replies[1] = "<replacement>second try</replacement>"
  neodraft.reject({ instruction = "warmer instead" })
  settle(buf)
  eq({ "keep", "second try", "keep" }, lines(buf))
  ok(fake.sent[2]:find("<selection>original text</selection>", 1, true), "retry starts from the original")
  ok(fake.sent[2]:find("rejected your last proposal", 1, true))
  eq({ "original text" }, session.get(buf).proposal.original)
  neodraft.reject()
  eq({ "keep", "original text", "keep" }, lines(buf))
  eq(0, marks(buf))
end)

it("reject opens the prompt when reprompt is on; cancelling leaves the original", function()
  require("neodraft.config").options.reprompt_on_reject = true
  local buf = fresh({ "original" })
  edit(buf, { 0, 0, 0, 8 }, "x", "<replacement>changed</replacement>")
  neodraft.reject()
  eq({ "original" }, lines(buf))
  eq(2, #api.nvim_list_wins(), "prompt window should be open")
  eq("neodraft-prompt", vim.bo.filetype)
  keys("<Esc><Esc>")
  vim.wait(100, function()
    return #api.nvim_list_wins() == 1
  end, 5)
  require("neodraft.config").options.reprompt_on_reject = false
  eq(1, #api.nvim_list_wins())
  eq({ "original" }, lines(buf))
  eq(0, marks(buf))
  eq(nil, session.get(buf).proposal)
end)

it("status line and streamed preview show while a request runs", function()
  local buf = fresh({ "one", "two" })
  local ui = require("neodraft.ui")
  local id = review.mark(buf, 0, 0, 0, 3)
  local spin = ui.spinner(buf, id)
  local function virt()
    for _, m in ipairs(api.nvim_buf_get_extmarks(buf, ui.spin_ns, 0, -1, { details = true })) do
      if m[4].virt_lines then
        return m[4].virt_lines
      end
    end
  end
  ok(virt()[1][1][1]:find("waiting for the AI", 1, true), "status visible immediately")
  spin.preview("first line\nsecond")
  vim.wait(250, function()
    return false
  end, 10)
  local v = virt()
  ok(v[1][1][1]:find("writing", 1, true))
  eq("first line", v[2][1][1])
  eq("second", v[3][1][1])
  spin.stop()
  eq(0, #api.nvim_buf_get_extmarks(buf, ui.spin_ns, 0, -1, {}))
  review.unmark(buf, id)
end)

-- review keys -----------------------------------------------------------------

it("a accepts when the cursor is on the proposal", function()
  local buf = fresh({ "before", "old text", "after" })
  edit(buf, { 1, 0, 1, 8 }, "x", "<replacement>new text</replacement>")
  eq({ 2, 0 }, api.nvim_win_get_cursor(0))
  keys("a")
  eq(nil, session.get(buf).proposal)
  eq({ "before", "new text", "after" }, lines(buf))
  eq("n", api.nvim_get_mode().mode)
  eq("", vim.fn.maparg("a", "n"))
  eq("", vim.fn.maparg("r", "n"))
  eq("", vim.fn.maparg("e", "n"))
end)

it("r rejects when the cursor is on the proposal", function()
  local buf = fresh({ "before", "old text", "after" })
  edit(buf, { 1, 0, 1, 8 }, "x", "<replacement>new text</replacement>")
  keys("r")
  eq({ "before", "old text", "after" }, lines(buf))
  eq(nil, session.get(buf).proposal)
end)

it("a, r and e keep their normal meaning off the proposal", function()
  local buf = fresh({ "before words", "old text", "after" })
  edit(buf, { 1, 0, 1, 8 }, "x", "<replacement>new text</replacement>")
  api.nvim_win_set_cursor(0, { 1, 0 })
  keys("aX<Esc>")
  eq("bXefore words", lines(buf)[1])
  api.nvim_win_set_cursor(0, { 3, 0 })
  keys("rZ")
  eq("Zfter", lines(buf)[3])
  api.nvim_win_set_cursor(0, { 1, 0 })
  keys("e")
  eq({ 1, 6 }, api.nvim_win_get_cursor(0))
  ok(session.get(buf).proposal, "proposal must still be pending")
  eq("new text", lines(buf)[2])
  neodraft.accept()
end)

it("a displaced buffer-local mapping comes back afterwards", function()
  local buf = fresh({ "old" })
  vim.keymap.set("n", "a", "ix<Esc>", { buffer = buf })
  edit(buf, { 0, 0, 0, 3 }, "x", "<replacement>new</replacement>")
  keys("a")
  eq(nil, session.get(buf).proposal)
  eq("ix<Esc>", vim.fn.maparg("a", "n"))
end)

-- quick actions ---------------------------------------------------------------

local function open_input(actions)
  local got = { "unset" }
  require("neodraft.ui").input({ title = "t", actions = actions }, function(t)
    got[1] = t
  end)
  return got
end

local function result(got)
  vim.wait(200, function()
    return got[1] ~= "unset"
  end, 5)
  return got[1]
end

local acts = { { name = "Shorten", prompt = "P-SHORT" }, { name = "Formalize", prompt = "P-FORMAL" }, { name = "Fix grammar", prompt = "P-FIX" } }

it("a number picks a quick action while the field is empty", function()
  fresh({ "x" })
  local got = open_input(acts)
  local virt
  for _, m in ipairs(api.nvim_buf_get_extmarks(0, require("neodraft.ui").list_ns, 0, -1, { details = true })) do
    virt = m[4].virt_lines
  end
  eq(4, #virt, "separator plus three actions")
  eq("Formalize ", virt[3][2][1])
  keys("2")
  eq("P-FORMAL", result(got))
  eq(1, #api.nvim_list_wins())
end)

it("a number typed inside an instruction is just text", function()
  fresh({ "x" })
  local got = open_input(acts)
  -- in a script, startinsert only takes effect after the first key, hence "i"
  keys("itop 3 items<CR>")
  eq("top 3 items", result(got))
end)

it("Tab highlights an action and Enter sends it; typed text wins", function()
  fresh({ "x" })
  local got = open_input(acts)
  keys("<Tab><Tab><Tab><Tab><S-Tab><CR>")
  eq("P-FIX", result(got))
  got = open_input(acts)
  keys("<Tab>my own words<CR>")
  eq("my own words", result(got))
end)

it("Enter on an empty field with nothing highlighted cancels", function()
  fresh({ "x" })
  local got = open_input(acts)
  keys("<CR>")
  eq(nil, result(got))
end)

it(":NeoDraft <action name> runs that action; a user list replaces the defaults", function()
  local cfg = require("neodraft.config")
  eq("Shorten", cfg.defaults.actions[1].name)
  local saved = cfg.options
  cfg.setup({ backend = "fake", reprompt_on_reject = false, actions = { { name = "Pirate", prompt = "Talk like a pirate." } } })
  eq(1, #cfg.options.actions)
  vim.api.nvim_create_user_command("NeoDraft", function(cmd)
    neodraft.command(cmd)
  end, { nargs = "*", range = true, force = true })
  local buf = fresh({ "hello" })
  fake.replies[1] = "<replacement>ahoy</replacement>"
  vim.cmd("1NeoDraft pirate")
  settle(buf)
  ok(fake.sent[1]:find("<instruction>\nTalk like a pirate.\n</instruction>", 1, true))
  neodraft.accept()
  cfg.options = saved
end)

-- :NeoDraft -------------------------------------------------------------------

it(":NeoDraft with a range and an inline instruction", function()
  vim.api.nvim_create_user_command("NeoDraft", function(cmd)
    neodraft.command(cmd)
  end, { nargs = "*", range = true, force = true })
  local buf = fresh({ "a", "b", "c" })
  fake.replies[1] = "<replacement>B1\nB2</replacement>"
  vim.cmd("2,3NeoDraft reset the tone")
  settle(buf)
  eq({ "a", "B1", "B2" }, lines(buf))
  ok(fake.sent[1]:find("<instruction>\nreset the tone\n</instruction>", 1, true))
  vim.cmd("NeoDraft reject")
  eq({ "a", "b", "c" }, lines(buf))
end)

it("visual selection becomes a charwise range", function()
  local buf = fresh({ "héllo wörld again" })
  vim.keymap.set("x", "<F5>", function()
    neodraft.edit_visual({ instruction = "x" })
  end, { buffer = buf })
  fake.replies[1] = "<replacement>X</replacement>"
  api.nvim_win_set_cursor(0, { 1, 0 })
  keys("wve<F5>")
  settle(buf)
  eq({ "héllo X again" }, lines(buf))
  eq("n", api.nvim_get_mode().mode)
  neodraft.reject()
  eq({ "héllo wörld again" }, lines(buf))
end)

it("linewise visual selection covers whole lines", function()
  local buf = fresh({ "one", "two", "three" })
  vim.keymap.set("x", "<F5>", function()
    neodraft.edit_visual({ instruction = "x" })
  end, { buffer = buf })
  fake.replies[1] = "<replacement>TWO\nTHREE</replacement>"
  api.nvim_win_set_cursor(0, { 3, 1 })
  keys("Vk<F5>")
  settle(buf)
  eq({ "one", "TWO", "THREE" }, lines(buf))
  neodraft.accept()
end)

-- backends ----------------------------------------------------------------------

it("claude_cli: first turn, later turns and forks build the right flags", function()
  local cli = require("neodraft.backend.claude_cli")
  local function has(args, a, b)
    for i, v in ipairs(args) do
      if v == a and (b == nil or args[i + 1] == b) then
        return true
      end
    end
    return false
  end
  local h = cli.start({ system = "SYS" })
  local args = cli.build_args(h)
  ok(has(args, "--session-id", h.session_id) and h.session_id:match("^%x+%-%x+%-4%x+%-%x+%-%x+$"), "new uuid")
  ok(has(args, "--tools", "") and has(args, "--system-prompt", "SYS") and has(args, "-p"))
  h.started = true
  args = cli.build_args(h)
  ok(has(args, "--resume", h.session_id) and not has(args, "--session-id") and not has(args, "--fork-session"))

  local f = cli.start({ system = "SYS", fork = { session_id = "src", cwd = "/tmp" } })
  args = cli.build_args(f)
  ok(has(args, "--resume", "src") and has(args, "--fork-session"))
  eq("/tmp", f.cwd)
  f.started, f.session_id = true, "forked"
  args = cli.build_args(f)
  ok(has(args, "--resume", "forked") and not has(args, "--fork-session"))
end)

it("anthropic: stream parser handles split chunks", function()
  local a = require("neodraft.backend.anthropic")
  local seen = {}
  local p = a.new_parser(function(c)
    seen[#seen + 1] = c
  end)
  local stream = table.concat({
    'event: message_start\ndata: {"type":"message_start","message":{}}\n\n',
    'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"hm"}}\n\n',
    'event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"<replacement>hi"}}\n\n',
    'event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"</replacement>"}}\n\n',
    'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}\n\n',
    'event: message_stop\ndata: {"type":"message_stop"}\n\n',
  })
  for i = 1, #stream, 7 do
    p.feed(stream:sub(i, i + 6))
  end
  local err, text = p.finish()
  eq(nil, err)
  eq("<replacement>hi</replacement>", text)
  eq({ "<replacement>hi", "</replacement>" }, seen)
end)

it("anthropic: errors, refusals and truncation are reported", function()
  local a = require("neodraft.backend.anthropic")
  local p = a.new_parser()
  p.feed('{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}')
  eq("authentication_error: invalid x-api-key", (p.finish()))

  p = a.new_parser()
  p.feed('event: error\ndata: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}\n\n')
  eq("overloaded_error: Overloaded", (p.finish()))

  p = a.new_parser()
  p.feed('data: {"type":"message_delta","delta":{"stop_reason":"refusal"}}\n')
  ok((p.finish()):find("declined", 1, true))

  p = a.new_parser()
  p.feed('data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"<replacement>half"}}\n')
  p.feed('data: {"type":"message_delta","delta":{"stop_reason":"max_tokens"}}\n')
  ok((p.finish()):find("max_tokens", 1, true))
end)

it("anthropic: request body and turn log", function()
  local a = require("neodraft.backend.anthropic")
  local h = a.start({ system = "SYS", fork = { context = "CTX" } })
  h.turns[1] = { user = "U1", assistant = "A1" }
  local body = a.build_body(h, "NOW")
  eq("claude-opus-5-5", body.model)
  eq(true, body.stream)
  eq("SYS", body.system)
  eq(1, #body.messages)
  local c = body.messages[1].content
  ok(c:find("CTX", 1, true) and c:find("U1", 1, true) and c:find("A1", 1, true))
  ok(c:sub(-3) == "NOW", "current request comes last")
end)

-- Claude Code transcripts -------------------------------------------------------

it("transcript: final text of each turn, skipping tools, sidechains and junk", function()
  local cs = require("neodraft.claude_sessions")
  local parsed = cs.parse(root .. "/tests/fixtures/session.jsonl")
  eq("/tmp/proj", parsed.cwd)
  eq("make it shorter", parsed.last_prompt)
  eq({
    { prompt = "write a PR description", text = "## Summary\n\nAdds the thing." },
    { prompt = "make it shorter", text = "Adds the thing." },
  }, parsed.responses)
end)

it("transcript: project folder naming", function()
  local cs = require("neodraft.claude_sessions")
  local dir = cs.project_dir("/Users/me/code/my.proj_x")
  ok(dir:sub(-#"/projects/-Users-me-code-my-proj-x") == "/projects/-Users-me-code-my-proj-x", dir)
end)

it("from_claude opens the last response as a draft tied to the session", function()
  local cs = require("neodraft.claude_sessions")
  local real = cs.list
  cs.list = function()
    local parsed = cs.parse(root .. "/tests/fixtures/session.jsonl")
    return { { id = "abcdef123456", cwd = "/tmp/proj", responses = parsed.responses, label = "x" } }
  end
  fake.started = {}
  neodraft.from_claude("last")
  cs.list = real
  local buf = api.nvim_get_current_buf()
  eq({ "Adds the thing." }, lines(buf))
  eq("markdown", vim.bo[buf].filetype)
  fake.replies = { "<replacement>Adds it.</replacement>" }
  neodraft.edit({ instruction = "shorter" })
  settle(buf)
  eq("abcdef123456", fake.started[1].fork.session_id)
  eq("/tmp/proj", fake.started[1].fork.cwd)
  neodraft.accept()
  eq({ "Adds it." }, lines(buf))
end)

-- report ------------------------------------------------------------------------

for _, f in ipairs(failed) do
  io.stdout:write("FAIL " .. f .. "\n\n")
end
io.stdout:write(("%d passed, %d failed\n"):format(passed, #failed))
os.exit(#failed == 0 and 0 or 1)
