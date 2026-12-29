-- nvim --clean --headless -u NONE -l tests/run.lua [core|biblatex|lualatex]
-- Run from the plugin root. The parts are independent and can run in parallel.
vim.opt.rtp:prepend(vim.fn.getcwd())
vim.o.swapfile = false
vim.env.XDG_CACHE_HOME = vim.fn.tempname()
local P = require("latex-preview")
P.setup({ open_cmd = "true %s", debounce = 20 })
local fails = 0
local function want(part) return not arg[1] or arg[1] == part end
local s, f, w
local function check(name, ok, extra)
  if not ok then fails = fails + 1 end
  print((ok and "ok    " or "FAIL  ") .. name .. (extra and ("  [" .. tostring(extra) .. "]") or ""))
end
local function idle(s) return vim.wait(60000, function() return not s.compiler.busy and not s.compiler.dirty end, 10) end
local function pdftext(s) return vim.fn.system({ "pdftotext", s.ready.pdf, "-" }) end
local function get(url) return vim.system({ "curl", "-s", "-w", "\n%{http_code}", url }):wait(10000).stdout end
local function edit(buf, l, text)
  vim.api.nvim_buf_set_lines(buf, l - 1, l, false, { text })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
  vim.wait(60)
end
-- pump the event loop while curl runs
local function aget(url)
  local out
  vim.system({ "curl", "-s", "-w", "\n%{http_code}", url }, {}, function(o) out = o.stdout end)
  vim.wait(10000, function() return out ~= nil end, 5)
  return out or ""
end

-- click-to-jump, through the real HTTP endpoint
local function click(word, page)
  local html = vim.fn.system({ "pdftotext", "-bbox", "-f", page, "-l", page, s.ready.pdf, "-" })
  local x0, y0, x1, y1 = html:match('<word xMin="([%d.]+)" yMin="([%d.]+)" xMax="([%d.]+)" yMax="([%d.]+)">' .. word)
  aget(("%sjump?n=%d&x=%f&y=%f"):format(s.server.url, page, (x0 + x1) / 2, (y0 + y1) / 2))
  vim.wait(1500)
  return vim.fs.basename(vim.api.nvim_buf_get_name(0)), vim.fn.expand("<cword>")
end

if want("core") then
vim.cmd.edit("tests/sample/main.tex")
local main = vim.api.nvim_get_current_buf()
local disk = vim.fn.readblob("tests/sample/main.tex")
P.start()
s = P._session()
idle(s)
check("first build", s.ready ~= nil, s.errors and vim.inspect(s.errors) or (s.ready and s.ready.ms .. " ms"))
if not s.ready then os.exit(1) end
check("preamble format in use", s.compiler.fmt and s.compiler.fmt.ok)
local t = pdftext(s)
check("references resolved", not t:find("??", 1, true) and not t:find("[?]", 1, true))
check("bibliography", t:find("Knuth", 1, true) ~= nil)

edit(main, 9, "Unsaved pangolins, " .. vim.api.nvim_buf_get_lines(main, 8, 9, false)[1])
idle(s)
check("unsaved edit rendered", pdftext(s):find("pangolins", 1, true) ~= nil, s.ready.ms .. " ms")
check("file on disk untouched", vim.fn.readblob("tests/sample/main.tex") == disk)
check("./ and ../ paths work", pdftext(s):find("DOTFILE", 1, true) and pdftext(s):find("PARENTFILE", 1, true))
check("no build files in project", vim.trim(vim.fn.system("find tests -type f | wc -l")) == "7")

local v = s.ready.version
edit(main, 13, "\\badmacro \\ref{sec:second}")
idle(s)
local d = vim.diagnostic.get(main)
check("error keeps last good pages", s.ready.version == v and s.errors ~= nil)
check("error diagnostic on line 13", d[1] and d[1].lnum == 12, d[1] and d[1].message)
edit(main, 13, "See section~\\ref{sec:second}, equation~\\eqref{eq:one} and \\cite{knuth}.")
idle(s)
check("recovers, refs intact", not s.errors and not pdftext(s):find("??", 1, true) and #vim.diagnostic.get(main) == 0)

vim.cmd.edit("tests/sample/macros.tex")
edit(0, 1, "\\newcommand{\\R}{\\mathrm{REALS}}")
idle(s)
check("unsaved preamble include rebuilds format", pdftext(s):find("REALS", 1, true) ~= nil)
vim.cmd("edit!")
s.compiler:request()
idle(s)
check("discarding it reverts", not pdftext(s):find("REALS", 1, true))
vim.cmd.buffer(main)

f, w = click("zebras", 1)
check("click jumps to exact word", f == "main.tex" and w == "zebras", f .. " " .. w)
f, w = click("walruses", 2)
check("click jumps into included file", f == "second.tex" and w == "walruses", f .. " " .. w)

local box, marked
local real = s.server.broadcast
s.server.broadcast = function(self, ev, data) if ev == "flash" then box = data end return real(self, ev, data) end
local set = vim.api.nvim_buf_set_extmark
vim.api.nvim_buf_set_extmark = function(b, n, l, c, o)
  if o.hl_group == "LatexPreviewFlash" then marked = vim.api.nvim_buf_get_text(b, l, c, l, o.end_col, {})[1] end
  return set(b, n, l, c, o)
end
click("walruses", 2)
vim.api.nvim_buf_set_extmark = set
check("click flashes the word in the preview", box and box.page == 2 and box.w > 10, box and vim.inspect(box):gsub("%s+", " "))
check("click flashes the word in Neovim", marked == "walruses", marked)
local left = vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_get_namespaces()["latex-preview-flash"], 0, -1, {})
check("flash is removed", #left == 0)

local got
s.server.broadcast = function(self, ev, data) if ev == "scroll" then got = data end return real(self, ev, data) end
P.sync()
vim.wait(3000, function() return got end)
check("forward sync from included file", got and got.page == 2, got and vim.inspect(got):gsub("%s+", " "))
vim.cmd.buffer(main)
vim.api.nvim_win_set_cursor(0, { 9, 0 })
got = nil
P.sync()
vim.wait(3000, function() return got end)
check("forward sync from main file", got and got.page == 1)

check("page is served as SVG", aget(s.server.url .. "page?n=1&v=1"):find("<svg", 1, true) ~= nil)
check("light by default", not aget(s.server.url):find('class="dark"', 1, true))
vim.cmd("runtime plugin/latex-preview.lua")
vim.cmd("LatexPreviewDarkToggle")
check("dark toggle command, kept on reload", aget(s.server.url):find('class="dark"', 1, true) ~= nil)
aget(s.server.url .. "dark")
check("d key switches the same setting", s.dark == false and not aget(s.server.url):find('class="dark"', 1, true))
check("wrong token refused", aget(("http://127.0.0.1:%d/nope/"):format(s.server.port)):match("404$") ~= nil)
check("wrong host refused", aget((s.server.url:gsub("127.0.0.1", "localhost"))):match("404$") ~= nil)
P.stop()
check("stops", P._session() == nil)
P.config.dark_mode = true
P.start()
check("dark_mode option", aget(P._session().server.url):find('class="dark"', 1, true) ~= nil)
P.stop()
end

local tmp = vim.fn.tempname() .. " dir"
vim.fn.mkdir(tmp, "p")
vim.fn.writefile(vim.fn.readfile("tests/sample/refs.bib"), tmp .. "/refs.bib")
local function build(name, lines)
  vim.fn.writefile(lines, tmp .. "/" .. name)
  vim.cmd.edit(vim.fn.fnameescape(tmp .. "/" .. name))
  P.start()
  local x = P._session()
  idle(x)
  return x
end
if want("biblatex") then
s = build("my paper.tex", { "\\documentclass{article}", "\\usepackage{biblatex}", "\\addbibresource{refs.bib}",
  "\\begin{document}", "Hello aardvark \\cite{knuth}.", "\\printbibliography", "\\end{document}" })
check("biblatex, spaces in path", s.ready and pdftext(s):find("Knuth", 1, true), s.errors and vim.inspect(s.errors))
if s.ready then
  f, w = click("aardvark", 1)
  check("click with spaces in path", f == "my paper.tex" and w == "aardvark", f .. " " .. w)
end
P.stop()
end
if want("lualatex") then
s = build("lua.tex", { "\\documentclass{article}", "\\usepackage{fontspec}", "\\begin{document}", "Lua wombat", "\\end{document}" })
check("lualatex", s.ready and pdftext(s):find("wombat", 1, true), s.ready and s.ready.ms .. " ms" or vim.inspect(s.errors))
P.stop()
end
print(fails == 0 and "ALL PASSED" or fails .. " FAILED")
os.exit(fails == 0 and 0 or 1)
