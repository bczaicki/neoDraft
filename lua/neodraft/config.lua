local M = {}

M.defaults = {
  -- "claude_cli" (your installed Claude Code) or "anthropic" (Messages API over curl)
  backend = "claude_cli",
  -- Global keys. Set a key to false to skip mapping it.
  keys = {
    edit = "<leader>ae", -- normal: whole buffer / refine proposal under cursor; visual: selection
  },
  -- Active only while a proposal is pending, and only with the cursor on it.
  review_keys = {
    accept = "a",
    reject = "r",
    refine = "e",
  },
  -- After rejecting a proposal, ask straight away for a different instruction
  -- on the same passage. Cancelling that prompt just leaves the original.
  reprompt_on_reject = true,
  claude = {
    cmd = "claude",
    model = nil, -- nil: your Claude Code default. e.g. "sonnet" for faster turns
    sessions_limit = 20, -- how many recent sessions `:NeoDraft claude` lists
  },
  anthropic = {
    model = "claude-opus-5-5",
    effort = "low", -- output_config.effort; false to omit
    max_tokens = 64000,
    fallbacks = true, -- server-side refusal fallback (beta header)
    base_url = "https://api.anthropic.com",
    api_key_env = "ANTHROPIC_API_KEY",
  },
}

M.options = vim.deepcopy(M.defaults)

function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  return M.options
end

return M
