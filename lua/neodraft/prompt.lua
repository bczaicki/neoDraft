local M = {}

M.system = [[
You are a writing partner working inside the user's text editor (Neovim). The user selects a passage of a document and tells you how to change it. A program applies your reply to the buffer, so the reply format matters.

How your reply is used:
- The program replaces exactly the text between <selection> and </selection> with whatever you put inside <replacement></replacement> tags. Put only the new passage there: no quotation marks around it, no commentary, no markers.
- Everything outside the selection is context so you can match it. It stays as it is; do not repeat it in the replacement.
- Any text you write outside the tags is shown to the user as a short note. Leave it out unless there is something they need to know, and keep it to one sentence.

How to edit:
- Make the change the instruction asks for and keep the rest of the passage the way the author wrote it. They chose those words; an instruction to shorten one sentence is not an invitation to restyle the paragraph.
- Match the document's conventions: its markup (Markdown or otherwise), its voice and spelling variant, and its line wrapping. If the text is hard-wrapped at a column, wrap the replacement the same way; if paragraphs are single long lines, keep them that way.
- The selection can begin or end mid-sentence. The replacement has to read correctly against the text immediately before and after it.
- The user may refine over several turns. Each message carries the current document, so trust it over your memory of earlier versions; earlier turns tell you what the user has already asked for.
- If the instruction is a question, or cannot be carried out, return the selection unchanged inside the tags and say why in a one-sentence note.
]]

--- Opens the first message of a draft forked from a Claude Code session.
M.fork_preface = [[
The user has opened one of your replies from this conversation as a draft in their text editor (Neovim) and will now revise it with you. The conversation so far is context for that work. From here on, each message contains the current draft with one passage marked by <selection></selection> and an instruction for changing that passage. A program replaces the selection with whatever you put inside <replacement></replacement> tags, so every reply needs those tags around the new passage and nothing else inside them. Text outside the tags is shown to the user as a brief note.]]

---@param p { before: string, selection: string, after: string, instruction: string, refine: boolean?, filetype: string? }
function M.build(p)
  local parts = {}
  if p.filetype and p.filetype ~= "" then
    parts[#parts + 1] = ("The document's filetype is `%s`."):format(p.filetype)
  end
  parts[#parts + 1] = "<document>\n"
    .. p.before
    .. "<selection>"
    .. p.selection
    .. "</selection>"
    .. p.after
    .. "\n</document>"
  if p.refine then
    parts[#parts + 1] = "The selection is the replacement you proposed last turn, "
      .. "possibly with the user's own edits. They want it changed further."
  end
  if p.rejected then
    parts[#parts + 1] = "The user rejected your last proposal for this passage. "
      .. "The selection is their original text again. Take a different approach this time."
  end
  parts[#parts + 1] = "<instruction>\n" .. p.instruction .. "\n</instruction>"
  -- Repeated here because a forked Claude Code session has a long history
  -- of ordinary chat replies pulling the other way.
  parts[#parts + 1] = "Reply with the new text for the selection inside <replacement></replacement> tags."
  return table.concat(parts, "\n\n")
end

--- Extract the replacement from a reply.
---@return string? body, string? note_or_error
function M.parse(reply)
  if type(reply) ~= "string" then
    return nil, "empty reply"
  end
  local open_s, open_e = reply:find("<replacement>", 1, true)
  if not open_s then
    return nil, "the reply had no <replacement> block"
  end
  -- last closing tag, so a passage that itself mentions the tag survives
  local close_s, search = nil, open_e + 1
  while true do
    local s = reply:find("</replacement>", search, true)
    if not s then
      break
    end
    close_s, search = s, s + 1
  end
  if not close_s then
    return nil, "the reply's <replacement> block was never closed (truncated?)"
  end
  local body = reply:sub(open_e + 1, close_s - 1)
  -- tags are usually on their own lines; that newline is not part of the text
  body = body:gsub("^\r?\n", "", 1):gsub("\r?\n$", "", 1)
  local note = reply:sub(1, open_s - 1) .. reply:sub(close_s + #"</replacement>")
  note = vim.trim(note)
  return body, note ~= "" and note or nil
end

return M
