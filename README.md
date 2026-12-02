# neoDraft

Forge flawless prose with AI, inside Neovim. Select a passage, say how it
should change, review the result as an inline diff, and keep refining until
it reads right. Inspired by [draftmux](https://draftmux.raine.dev).

Requirements:

- Neovim 0.10+
- Either [Claude Code](https://claude.com/claude-code) on your `PATH` or an
  Anthropic API key

## Use

1. Select text and press the edit key (`<leader>ae` by default), or run
   `:'<,'>NeoDraft`. In normal mode the target is the whole buffer.
2. Type an instruction in the prompt and press `<CR>`, or pick one of the
   quick actions listed under the field: press its number while the field
   is empty, or `<Tab>` to it and press `<CR>`. `<Esc>` then `<Esc>` (or
   `<C-c>`) cancels.
3. While you wait, the passage is highlighted and a status line next to it
   counts the seconds, then shows the reply as it is written.
4. The new text appears in place with changed words highlighted, and the old
   text is shown above it.
5. With the cursor on the proposal:

   | Key | Action                                        |
   | --- | --------------------------------------------- |
   | `a` | accept                                        |
   | `r` | reject, then ask what to try instead          |
   | `e` | give another instruction for the same passage |

   These keys only act on the proposal's lines and only while one is
   pending. Everywhere else `a`, `r` and `e` do what they always do.

Rejecting restores your original and goes straight back to the prompt, so
you can keep going with a different instruction; the AI is told its last
attempt was turned down. Cancel that prompt to stop with your original text.
Set `reprompt_on_reject = false` to make reject only restore.

The AI remembers earlier instructions for the buffer, so "make that warmer"
works on the second turn.

### Commands

| Command                          |                                                                      |
| -------------------------------- | -------------------------------------------------------------------- |
| `:[range]NeoDraft [instruction]` | edit the range (or whole buffer); prompts if no instruction is given |
| `:[range]NeoDraft shorten`       | run a quick action by name                                           |
| `:NeoDraft accept` / `reject`    | resolve the pending proposal                                         |
| `:NeoDraft cancel`               | stop a running request                                               |
| `:NeoDraft reset`                | start a fresh AI conversation for this buffer                        |
| `:NeoDraft claude [last\|all]`   | open a Claude Code response as a draft (below)                       |
| `:NeoDraft yank`                 | copy the buffer to the system clipboard                              |

### Editing a Claude Code response

Run `:NeoDraft claude` in the directory where a Claude Code session ran. Pick
a session and its last response opens in a scratch Markdown buffer. Edits in
that buffer run in a fork of the session, so the AI has the whole
conversation as context and the original session is not modified.

- `:NeoDraft claude last` skips the picker and takes the newest session.
- `:NeoDraft claude all` also lets you choose an earlier response.
- `:NeoDraft yank` copies the finished text so you can paste it back.

A forked turn resends the session's context, so drafts from very long
sessions cost more per edit than ordinary ones.

## Install

lazy.nvim:

```lua
{
  "bczaicki/neoDraft",
  cmd = "NeoDraft",
  keys = { { "<leader>ae", mode = { "n", "x" } } },
  opts = {},
}
```

## Configure

Defaults:

```lua
require("neodraft").setup({
  backend = "claude_cli", -- or "anthropic"
  keys = { edit = "<leader>ae" }, -- false to skip
  review_keys = { accept = "a", reject = "r", refine = "e" },
  reprompt_on_reject = true,
  -- quick actions under the instruction field (this list replaces the defaults)
  actions = {
    { name = "Shorten", prompt = "Shorten this. Cut what isn't needed..." },
    { name = "Formalize", prompt = "..." },
    { name = "Simplify", prompt = "..." },
    { name = "Fix grammar", prompt = "..." },
    { name = "Clarify", prompt = "..." },
  },
  claude = {
    cmd = "claude",
    model = nil, -- nil: your Claude Code default; "sonnet" etc. to override
    sessions_limit = 20,
  },
  anthropic = {
    model = "claude-opus-5-5",
    effort = "low",
    max_tokens = 64000,
    fallbacks = true, -- server-side refusal fallback (beta)
    base_url = "https://api.anthropic.com",
    api_key_env = "ANTHROPIC_API_KEY",
  },
})
```

Highlight groups: `NeoDraftAdd`, `NeoDraftDelete`, `NeoDraftContext`,
`NeoDraftHint`, `NeoDraftPending`, `NeoDraftStatus`, `NeoDraftAction`,
`NeoDraftActionKey`, `NeoDraftActionSelected`.

### Backends

**`claude_cli`** runs `claude -p` once per turn with all tools and MCP
servers disabled, and resumes one session per buffer. Those sessions live
under Neovim's cache directory, so they stay out of your projects' `claude
--resume` lists.

**`anthropic`** calls the Messages API with curl. Credentials come from
`$ANTHROPIC_API_KEY`, `$ANTHROPIC_AUTH_TOKEN`, or `ant auth login`, and are
passed to curl on stdin. It cannot fork a Claude Code session; for
`:NeoDraft claude` it receives the session's last three turns as text.

A backend is a table with `start(opts)` and `send(handle, text, callbacks)`;
see `lua/neodraft/backend/init.lua`. Register your own with
`require("neodraft.backend").register(name, impl)`.

## Tests

```sh
nvim --headless -u NONE -l tests/run.lua
```

## License

MIT
