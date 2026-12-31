if vim.g.loaded_latex_preview then return end
vim.g.loaded_latex_preview = true
local function cmd(name, fn, desc)
  vim.api.nvim_create_user_command(name, function() require("latex-preview")[fn]() end, { desc = desc })
end
cmd("LatexPreview", "start", "Start (or reopen) the live LaTeX preview")
cmd("LatexPreviewStop", "stop", "Stop the live LaTeX preview")
cmd("LatexPreviewSync", "sync", "Scroll the preview to the cursor")
cmd("LatexPreviewFollowToggle", "toggle_follow", "Toggle preview following the cursor")
cmd("LatexPreviewDarkToggle", "toggle_dark", "Toggle dark mode in the preview")
cmd("LatexPreviewStatusToggle", "toggle_status", "Toggle the status box in the preview")
cmd("LatexPreviewWarningsToggle", "toggle_warnings", "Toggle LaTeX errors in the preview's status box")
