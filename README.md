# latex-preview.nvim

Fully vibe-coded Typst-style live preview for LaTeX in Neovim: updates as you type, without saving.

![Typing in Neovim while the preview updates after each key](assets/typing.gif)

*Editing page 40 of a 60-page document, recorded at real speed. The time in the corner is the compile time.*

## Speed

| Document | From key press to updated page | `latexmk` build after the same edit |
| --- | --- | --- |
| 2 pages | 45 ms | 378 ms |
| 61 pages | 76 ms | 433 ms |

These are single key presses about a second apart. Steady typing is faster: in the demo above, updates compile in about
16 ms.

Medians on an Apple M2 with TeX Live 2023 and pdfLaTeX, for text and maths without images. The `latexmk` times do not
include saving the file or reloading a PDF viewer. The first build, and the first use of a new font, take longer.

Click a word to jump to it in the source:

![Clicking words in the preview moves the cursor in Neovim](assets/click.gif)

## Requirements

- Neovim 0.10 or newer
- A TeX distribution, such as [TeX Live](https://tug.org/texlive/) or [MacTeX](https://tug.org/mactex/)
- [Poppler](https://poppler.freedesktop.org), explained below

### What is Poppler, and why is it needed?

LaTeX produces a PDF. Poppler is a free set of small command-line tools for reading PDFs, and this plugin uses three of them:

| Tool | What the plugin uses it for |
| --- | --- |
| `pdftocairo` | Turns each page into an image the browser can show |
| `pdftotext` | Finds which word you clicked |
| `pdfinfo` | Reads the number and size of the pages |

To install poppler:

| System | Command |
| --- | --- |
| macOS (Homebrew) | `brew install poppler` |
| Debian, Ubuntu | `sudo apt install poppler-utils` |
| Fedora | `sudo dnf install poppler-utils` |
| Arch | `sudo pacman -S poppler` |

To check that it worked, run `pdftocairo -v`. It should print a version number.

## Install

### vim.pack

Built into Neovim 0.12 and newer.

```lua
vim.pack.add({ "https://github.com/KieranMang/latex-preview.nvim" })
```

### lazy.nvim

```lua
{ "KieranMang/latex-preview.nvim", ft = "tex", opts = {} }
```

### packer.nvim

```lua
use("KieranMang/latex-preview.nvim")
```

### mini.deps

```lua
MiniDeps.add("KieranMang/latex-preview.nvim")
```

### vim-plug

```vim
Plug 'KieranMang/latex-preview.nvim'
```

### No plugin manager

```sh
git clone https://github.com/KieranMang/latex-preview.nvim \
  ~/.local/share/nvim/site/pack/plugins/start/latex-preview.nvim
```

## Use

Open a `.tex` file and run `:LatexPreview`.

| Command | Action |
| --- | --- |
| `:LatexPreview` | Start, or reopen the browser page |
| `:LatexPreviewStop` | Stop |
| `:LatexPreviewSync` | Scroll the preview to the cursor |
| `:LatexPreviewFollowToggle` | Follow the cursor as it moves |
| `:LatexPreviewDarkToggle` | Switch dark mode on or off |
| `:LatexPreviewWarningsToggle` | Show or hide LaTeX errors in the corner of the preview |
| `:LatexPreviewStatusToggle` | Show or hide the whole box in the corner |

Click a word in the preview to jump to it in the source. The word flashes briefly in both places; change the color in
Neovim with the `LatexPreviewFlash` highlight group.

In the browser, pinch or press `+` and `-` to zoom, and `0` to reset it. Press `d` for dark mode.

The preview reopens each document at the page and zoom you left it at. In an app window, which has no tabs or address
bar, it also reopens in the same place on the screen. This works in Chrome, Edge and Brave. On macOS:

```lua
open_cmd = 'open -na "Google Chrome" --args --app=%s'
```

The box in the bottom right corner shows the compile time, or the error if a build fails. To hide errors but keep the
time, turn warnings off; to hide everything, turn the status box off. Errors still appear in Neovim as diagnostics.

## Options

```lua
require("latex-preview").setup({
  engine = "pdflatex",        -- overridden by "% !TEX program = ..." or use of fontspec
  debounce = 15,              -- ms of quiet before compiling (leading-edge when idle)
  timeout = 60000,            -- ms before a build is killed
  follow_cursor = false,      -- scroll the preview as the cursor moves
  precompile_preamble = true, -- much faster; pdflatex only
  shell_escape = false,       -- lets documents run programs (minted needs it)
  dark_mode = false,          -- start with dark pages; press d in the browser to switch
  show_status = true,         -- the box in the bottom right corner of the preview
  show_warnings = true,       -- LaTeX errors in that box; Neovim diagnostics are not affected
  open_cmd = nil,             -- e.g. "firefox %s"; default browser if nil
})
```

## How it works

Unsaved buffers are copied to a private directory under `stdpath("cache")` and compiled there, so nothing is written
to your project. For pdfLaTeX and LuaLaTeX, a small pool of pre-warmed engine workers waits on `stdin` after loading
the preamble (precompiled into a `.fmt` on pdfLaTeX and reused across restarts) and, on long documents, the prefix
before the edited region (substituting measured `tikzpicture` blocks and splitting inside large `\input` files). Hot
pdfLaTeX previews skip Type 1 font subsetting and `ls-R` scans, while a cancellable background pass produces the
settled standalone PDF with up-to-date cross-references, contents, and bibliography. Pages are rendered to SVG by a
persistent Poppler+Cairo FFI worker when available (falling back to `pdftocairo`) and pushed directly over SSE. If a
build fails, the last good pages stay up and the error is shown in the page and as a diagnostic.

## Limits

- XeLaTeX works without the precompiled preamble or warm worker pool, and LuaLaTeX warms up more slowly between rapid bursts than pdfLaTeX.
- Links inside the PDF are not clickable.
- `minted` and similar need `shell_escape = true`, which lets the document run programs.
- Unsaved edits to a file included as `./name` may only appear once saved.
- Files outside the main file's directory are only picked up once saved, and do not trigger a rebuild.

## Test

    nvim --clean --headless -u NONE -l tests/run.lua [core|biblatex|lualatex|fast]

## License

MIT
