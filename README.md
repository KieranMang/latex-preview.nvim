# latex-preview.nvim

Typst-style live preview for LaTeX in Neovim: updates as you type, without saving.

Needs Neovim 0.10+, a TeX distribution (`pdflatex`, `synctex`) and poppler (`pdftocairo`, `pdftotext`, `pdfinfo`).

## Install

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{ "KieranMang/latex-preview.nvim", ft = "tex", opts = {} }
```

Any other plugin manager works too; calling `require("latex-preview").setup({})` is optional.

Poppler: `brew install poppler` on macOS, `apt install poppler-utils` on Debian and Ubuntu.

## Use

Open a `.tex` file and run `:LatexPreview`.

| Command | Action |
| --- | --- |
| `:LatexPreview` | Start, or reopen the browser page |
| `:LatexPreviewStop` | Stop |
| `:LatexPreviewSync` | Scroll the preview to the cursor |
| `:LatexPreviewFollowToggle` | Follow the cursor as it moves |

Click the preview to jump to the source. `+`, `-` and `0` zoom.

## Options

The defaults:

```lua
opts = {
  engine = "pdflatex",        -- overridden by "% !TEX program = ..." or use of fontspec
  debounce = 150,             -- ms of quiet before compiling
  timeout = 60000,            -- ms before a build is killed
  follow_cursor = false,      -- scroll the preview as the cursor moves
  precompile_preamble = true, -- much faster; pdflatex only
  shell_escape = false,       -- lets documents run programs (minted needs it)
  open_cmd = nil,             -- e.g. "firefox %s"; default browser if nil
}
```

## How it works

Unsaved buffers are copied to a private directory under `stdpath("cache")` and compiled there, so nothing is written
to your project. The preamble is precompiled into a format file (pdfLaTeX only). If a build fails, the last good pages
stay up and the error is shown in the page and as a diagnostic.

## Limits

- Every edit recompiles the whole document body, so long documents update more slowly.
- LuaLaTeX and XeLaTeX work without the precompiled preamble, so they are slower.
- Links inside the PDF are not clickable.
- `minted` and similar need `shell_escape = true`, which lets the document run programs.
- Unsaved edits to a file included as `./name` may only appear once saved.
- Files outside the main file's directory are only picked up once saved, and do not trigger a rebuild.

## Test

    nvim --clean --headless -u NONE -l tests/run.lua [core|biblatex|lualatex]

## License

MIT
