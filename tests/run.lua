-- nvim --clean --headless -u NONE -l tests/run.lua [core|biblatex|lualatex|fast]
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
aget(s.server.url .. "view?page=2&x=0.1&y=0.25&zoom=1.5")
aget(s.server.url .. "view?page=2&x=0.1&y=oops&zoom=9")
aget(s.server.url .. "window?x=-300&y=40&w=640&h=520")
aget(s.server.url .. "window?x=1&y=2&w=3")
check("wrong token refused", aget(("http://127.0.0.1:%d/nope/"):format(s.server.port)):match("404$") ~= nil)
check("wrong host refused", aget((s.server.url:gsub("127.0.0.1", "localhost"))):match("404$") ~= nil)
P.stop()
check("stops", P._session() == nil)
P.config.dark_mode = true
P.start()
check("position remembered, bad values ignored", vim.deep_equal(P._session().view, { page = 2, x = 0.1, y = 0.25, zoom = 1.5 }),
  vim.inspect(P._session().view))
w = nil
vim.system({ "sh", "-c", 'curl -s -N -m 1 "$0"', P._session().server.url .. "events" }, {}, function(o) w = o.stdout end)
vim.wait(4000, function() return w ~= nil end, 10)
local sent = vim.json.decode((w or ""):match("event: window\ndata: ([^\n]+)") or "{}")
check("window position sent to the page", vim.deep_equal(sent, { x = -300, y = 40, w = 640, h = 520 }), w and vim.inspect(sent))
w = nil
check("dark_mode option", aget(P._session().server.url):find('class="dark"', 1, true) ~= nil)
local shown
local function watch()
  s = P._session()
  local bc = s.server.broadcast
  s.server.broadcast = function(self, ev, data) if ev == "display" then shown = data end return bc(self, ev, data) end
end
watch()
P.toggle_status()
check("status toggle, kept on reload", shown and shown.status == false and shown.warnings == true
  and aget(s.server.url):find('class="dark no-status"', 1, true) ~= nil)
P.toggle_status()
P.toggle_warnings()
check("warnings toggle", shown.status == true and shown.warnings == false
  and not aget(s.server.url):find('class="dark no-status"', 1, true))
P.stop()
P.config.dark_mode, P.config.show_status, P.config.show_warnings = false, false, false
P.start()
s = P._session()
check("show_status and show_warnings options", s.warnings == false and aget(s.server.url):find('class="no-status"', 1, true) ~= nil)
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
local lbuf = vim.api.nvim_get_current_buf()
check("lualatex", s.ready and pdftext(s):find("wombat", 1, true), s.ready and s.ready.ms .. " ms" or vim.inspect(s.errors))
-- Wait for pre-warmed LuaLaTeX worker to become ready, then verify fast unsaved edit!
vim.wait(4000, function()
  for _, w in ipairs(s.compiler.pool) do
    if w.state == "ready" then return true end
  end
  return false
end, 10)
local lv = s.ready.version
vim.api.nvim_buf_set_lines(lbuf, 3, 4, false, { "Lua quetzal warm" })
vim.api.nvim_exec_autocmds("TextChangedI", { buffer = lbuf })
vim.wait(10000, function() return s.ready and s.ready.version > lv end, 5)
local warm_lua_ms = s.ready.ms
idle(s)
check("lualatex warm edit rendered", pdftext(s):find("quetzal", 1, true) ~= nil, warm_lua_ms .. " ms")
check("lualatex warm edit fast (< 250 ms)", warm_lua_ms < 250, warm_lua_ms .. " ms")
-- Error + recovery in LuaLaTeX
local lverr = s.ready.version
vim.api.nvim_buf_set_lines(lbuf, 3, 4, false, { "\\badluamacro quetzal" })
vim.api.nvim_exec_autocmds("TextChangedI", { buffer = lbuf })
vim.wait(10000, function() return s.errors ~= nil end, 10)
idle(s)
check("lualatex error keeps last good pages", s.ready.version == lverr and s.errors ~= nil)
vim.api.nvim_buf_set_lines(lbuf, 3, 4, false, { "Lua recovered ok" })
vim.api.nvim_exec_autocmds("TextChangedI", { buffer = lbuf })
vim.wait(10000, function() return s.ready and s.ready.version > lverr end, 10)
idle(s)
check("lualatex recovers cleanly", not s.errors and pdftext(s):find("recovered", 1, true) ~= nil)
local lua_pids = {}
for _, w in ipairs(s.compiler.pool) do if w.pid then lua_pids[w.pid] = true end end
if s.renderer and s.renderer.pid then lua_pids[s.renderer.pid] = true end
P.stop()
vim.wait(150)
local lua_alive = 0
for pid in pairs(lua_pids) do if vim.uv.kill(pid, 0) == 0 then lua_alive = lua_alive + 1 end end
check("lualatex no leftover processes", lua_alive == 0)
end

if want("fast") then
  P.setup({ open_cmd = "true %s", debounce = 15 })
  local fdir = vim.fn.tempname() .. "_fast"
  vim.fn.mkdir(fdir .. "/chapters", "p")

  local para = "The quick brown fox jumps over the lazy dog and considers zebras with $\\sum_{k=1}^n k^2$ and \\ref{sec:1} and \\ref{sec:end}."
  local ch_mid_lines = {
    "\\section{Included Middle}\\label{sec:incmid}",
    "Included middle chapter intro mentions narwhals uniquely. " .. para,
    "",
  }
  for k = 1, 12 do
    ch_mid_lines[#ch_mid_lines + 1] = ("\\subsection{Included Sub %d}"):format(k)
    ch_mid_lines[#ch_mid_lines + 1] = para
    ch_mid_lines[#ch_mid_lines + 1] = ""
    ch_mid_lines[#ch_mid_lines + 1] = para
    ch_mid_lines[#ch_mid_lines + 1] = ""
  end
  local ch_mid_deep_line = #ch_mid_lines + 1
  ch_mid_lines[ch_mid_deep_line] = "Deep included marker axolotls appear here. " .. para
  ch_mid_lines[#ch_mid_lines + 1] = ""
  ch_mid_lines[#ch_mid_lines + 1] = "\\begin{tikzpicture}\\draw (0,0) circle (0.8);\\end{tikzpicture}"
  local ch_end_lines = {
    "\\section{Included End}\\label{sec:incend}",
    "Included end chapter mentions capybaras uniquely. " .. para,
    "",
    para,
  }
  vim.fn.writefile(ch_mid_lines, fdir .. "/chapters/ch_mid.tex")
  vim.fn.writefile(ch_end_lines, fdir .. "/chapters/ch_end.tex")

  local doc_lines = {
    "\\documentclass{article}",
    "\\usepackage{amsmath,amssymb,tikz,hyperref}",
    "\\title{Fast Incremental Test}",
    "\\author{Suite}",
    "\\begin{document}",
    "\\maketitle",
    "\\tableofcontents",
  }
  local start_line, mid_line, end_line
  for i = 1, 34 do
    doc_lines[#doc_lines + 1] = ("\\section{Section %d}\\label{sec:%d}"):format(i, i)
    doc_lines[#doc_lines + 1] = ("Marker secmark%d here. "):format(i) .. para
    if i == 1 then start_line = #doc_lines end
    if i == 17 then mid_line = #doc_lines end
    doc_lines[#doc_lines + 1] = ""
    doc_lines[#doc_lines + 1] = para
    doc_lines[#doc_lines + 1] = ""
    doc_lines[#doc_lines + 1] = ("\\begin{equation}\\label{eq:%d}\\int_0^\\infty e^{-x^2}\\,dx = %d\\end{equation}"):format(i, i)
    doc_lines[#doc_lines + 1] = para
    doc_lines[#doc_lines + 1] = ""
    if i == 3 then
      doc_lines[#doc_lines + 1] = "\\begin{center}\\begin{tikzpicture}\\draw (0,0) rectangle (2,1); \\node at (1,0.5) {Box};\\end{tikzpicture}\\end{center}"
      doc_lines[#doc_lines + 1] = ""
    end
    if i == 10 then
      doc_lines[#doc_lines + 1] = "\\input{chapters/ch_mid}"
      doc_lines[#doc_lines + 1] = ""
    end
  end
  doc_lines[#doc_lines + 1] = "\\section{Final Section}\\label{sec:end}"
  doc_lines[#doc_lines + 1] = "Final marker endmark here. " .. para
  end_line = #doc_lines
  doc_lines[#doc_lines + 1] = ""
  doc_lines[#doc_lines + 1] = "\\input{chapters/ch_end}"
  doc_lines[#doc_lines + 1] = "\\end{document}"

  local fmain = fdir .. "/main.tex"
  vim.fn.writefile(doc_lines, fmain)
  vim.cmd.edit(vim.fn.fnameescape(fmain))
  local mbuf = vim.api.nvim_get_current_buf()
  P.start()
  s = P._session()
  idle(s)
  check("long doc first build", s.ready ~= nil and #s.ready.pages > 10, s.ready and (#s.ready.pages .. " pages"))
  check("unembedded fast font map active", s.compiler.noemb_map_dir ~= nil and s.compiler.fonts_conf ~= nil and not s.compiler.no_noemb)
  check("empty TEXMFDBS fast path active", s.compiler.empty_dbs_dir ~= nil and next(s.compiler.tex_dirs) ~= nil and not s.compiler.no_fast_dbs)
  check("TikZ prefix box-cache populated", next(s.compiler.tikz_boxes) ~= nil)

  local function page_of(pdf, needle)
    local txt = vim.fn.system({ "pdftotext", pdf, "-" })
    local pg = 1
    for chunk in (txt .. "\f"):gmatch("(.-)\f") do
      if chunk:find(needle, 1, true) then return pg end
      pg = pg + 1
    end
    return 1
  end

  local function wait_version(sess, prev_v)
    return vim.wait(15000, function() return sess.ready and sess.ready.version > prev_v end, 2)
  end

  local p_start = page_of(s.ready.pdf, "secmark1 ")
  local p_mid = page_of(s.ready.pdf, "secmark17 ")
  local p_end = page_of(s.ready.pdf, "endmark ")
  local p_inc = page_of(s.ready.pdf, "axolotls")

  -- 1. Edit at START of document
  vim.api.nvim_win_set_cursor(0, { start_line, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = mbuf })
  vim.wait(450)
  local v0 = s.ready.version
  vim.api.nvim_buf_set_lines(mbuf, start_line - 1, start_line, false, { "STARTEDIT secmark1 here. " .. para })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = mbuf })
  check("start edit fast update", wait_version(s, v0), s.ready and (s.ready.ms .. " ms"))
  local svg_start_fast = aget(("%spage?n=%d&v=%d"):format(s.server.url, p_start, s.ready.version))
  check("start edit SVG served", svg_start_fast:find("<svg", 1, true) ~= nil)
  idle(s)
  check("start edit settled", pdftext(s):find("STARTEDIT", 1, true) ~= nil)

  -- 2. Edit in MIDDLE of document (including click-to-jump on fast partial page!)
  vim.api.nvim_win_set_cursor(0, { mid_line, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = mbuf })
  vim.wait(500)
  v0 = s.ready.version
  vim.api.nvim_buf_set_lines(mbuf, mid_line - 1, mid_line, false, { "MIDEDIT quokkas secmark17 here. " .. para })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = mbuf })
  check("middle edit fast update", wait_version(s, v0), s.ready and (s.ready.ms .. " ms"))
  local svg_mid_fast = aget(("%spage?n=%d&v=%d"):format(s.server.url, p_mid, s.ready.version))
  check("middle edit SVG served", svg_mid_fast:find("<svg", 1, true) ~= nil)
  -- Click-to-jump and forward sync work immediately on the fast partial page (before settle!)
  local src_mid = s.ready.page_sources and s.ready.page_sources[p_mid] or { pdf = s.ready.pdf, page = p_mid }
  local html_mid = vim.fn.system({ "pdftotext", "-bbox", "-f", tostring(src_mid.page), "-l", tostring(src_mid.page), src_mid.pdf, "-" })
  local mx0, my0, mx1, my1 = html_mid:match('<word xMin="([%d.]+)" yMin="([%d.]+)" xMax="([%d.]+)" yMax="([%d.]+)">quokkas')
  if mx0 then
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    aget(("%sjump?n=%d&x=%f&y=%f"):format(s.server.url, p_mid, (mx0 + mx1) / 2, (my0 + my1) / 2))
    vim.wait(1000, function() return vim.fn.expand("<cword>") == "quokkas" end, 10)
  end
  check("click-to-jump on fast partial page", vim.fn.expand("<cword>") == "quokkas", vim.fn.expand("<cword>"))
  local fgot
  local real_bc = s.server.broadcast
  s.server.broadcast = function(self, ev, data) if ev == "scroll" then fgot = data end return real_bc(self, ev, data) end
  vim.api.nvim_win_set_cursor(0, { mid_line, 0 })
  P.sync()
  vim.wait(2000, function() return fgot ~= nil end, 10)
  s.server.broadcast = real_bc
  check("forward sync on fast partial page", fgot and fgot.page == p_mid, fgot and ("p." .. fgot.page .. " vs p." .. p_mid))
  idle(s)
  check("middle edit settled", pdftext(s):find("MIDEDIT", 1, true) ~= nil)

  -- 3. Edit at END of document
  vim.api.nvim_win_set_cursor(0, { end_line, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = mbuf })
  vim.wait(500)
  v0 = s.ready.version
  vim.api.nvim_buf_set_lines(mbuf, end_line - 1, end_line, false, { "ENDEDIT endmark here. " .. para })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = mbuf })
  check("end edit fast update", wait_version(s, v0), s.ready and (s.ready.ms .. " ms"))
  local svg_end_fast = aget(("%spage?n=%d&v=%d"):format(s.server.url, p_end, s.ready.version))
  check("end edit SVG served", svg_end_fast:find("<svg", 1, true) ~= nil)
  idle(s)
  check("end edit settled", pdftext(s):find("ENDEDIT", 1, true) ~= nil)

  -- Verify multi-checkpoint retention after jumping from mid -> end!
  local has_prev_ckpt = false
  if s.compiler.prev_ckpt then
    for _, w in ipairs(s.compiler.pool) do
      if w.ckpt_key == s.compiler.prev_ckpt.key then has_prev_ckpt = true; break end
    end
  end
  check("multi-checkpoint retains previous section worker", has_prev_ckpt)

  -- Verify SSE direct SVG push delivers both `ready` and `page` events over /events!
  local sse_sock = vim.uv.new_tcp()
  local sse_buf = ""
  local sse_connected = false
  sse_sock:connect("127.0.0.1", s.server.port, function(err)
    if err then return end
    sse_sock:write(("GET /%s/events HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n"):format(s.server.token, s.server.port))
    sse_sock:read_start(function(rerr, chunk)
      if not rerr and chunk then
        sse_buf = sse_buf .. chunk
        sse_connected = true
      end
    end)
  end)
  vim.wait(2000, function() return sse_connected end, 5)
  v0 = s.ready.version
  vim.api.nvim_buf_set_lines(mbuf, end_line - 1, end_line, false, { "SSEPUSH endmark here. " .. para })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = mbuf })
  vim.wait(5000, function() return sse_buf:find("event: page\n", 1, true) ~= nil and sse_buf:find("<svg", 1, true) ~= nil end, 5)
  check("SSE pushes rendered SVG directly", sse_buf:find("event: page\n", 1, true) ~= nil and sse_buf:find("<svg", 1, true) ~= nil)
  if not sse_sock:is_closing() then sse_sock:close() end
  idle(s)

  -- 4. Deep edit INSIDE large INCLUDED file (unsaved!) + error and recovery inside included file
  local inc_disk = vim.fn.readblob(fdir .. "/chapters/ch_mid.tex")
  vim.cmd.edit(vim.fn.fnameescape(fdir .. "/chapters/ch_mid.tex"))
  local incbuf = vim.api.nvim_get_current_buf()
  vim.api.nvim_win_set_cursor(0, { ch_mid_deep_line, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = incbuf })
  vim.wait(550)
  check("deep split inside large included file", s.compiler.target_ckpt and s.compiler.target_ckpt.sub_file ~= nil and (s.compiler.target_ckpt.sub_split or 1) > 1,
    s.compiler.target_ckpt and s.compiler.target_ckpt.key)
  v0 = s.ready.version
  vim.api.nvim_buf_set_lines(incbuf, ch_mid_deep_line - 1, ch_mid_deep_line, false, { "INCEDIT axolotls updated unsaved. " .. para })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = incbuf })
  check("included file fast update", wait_version(s, v0), s.ready and (s.ready.ms .. " ms"))
  check("included file SVG served", aget(("%spage?n=%d&v=%d"):format(s.server.url, p_inc, s.ready.version)):find("<svg", 1, true) ~= nil)
  -- Forward sync works from deep-split included file even before settle!
  local igot
  local real_bc2 = s.server.broadcast
  s.server.broadcast = function(self, ev, data) if ev == "scroll" then igot = data end return real_bc2(self, ev, data) end
  vim.api.nvim_win_set_cursor(0, { ch_mid_deep_line, 0 })
  P.sync()
  vim.wait(2000, function() return igot ~= nil end, 10)
  s.server.broadcast = real_bc2
  check("forward sync on deep-split included file", igot and igot.page == p_inc, igot and ("p." .. igot.page .. " vs p." .. p_inc))
  idle(s)
  check("included file edit settled", pdftext(s):find("INCEDIT", 1, true) ~= nil)
  check("included file untouched on disk", vim.fn.readblob(fdir .. "/chapters/ch_mid.tex") == inc_disk)

  -- Error in deep included file & recovery
  local v_err = s.ready.version
  vim.api.nvim_buf_set_lines(incbuf, ch_mid_deep_line - 1, ch_mid_deep_line, false, { "\\badincludedmacro axolotls. " .. para })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = incbuf })
  vim.wait(5000, function() return s.errors ~= nil end, 10)
  idle(s)
  local inc_diag = vim.diagnostic.get(incbuf)
  check("included error keeps last good pages", s.ready.version == v_err and s.errors ~= nil)
  check("included error diagnostic on exact deep line", inc_diag[1] and inc_diag[1].lnum == ch_mid_deep_line - 1, inc_diag[1] and inc_diag[1].message)
  vim.api.nvim_buf_set_lines(incbuf, ch_mid_deep_line - 1, ch_mid_deep_line, false, { "INCEDIT axolotls recovered. " .. para })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = incbuf })
  wait_version(s, v_err)
  idle(s)
  check("included error recovers cleanly", not s.errors and #vim.diagnostic.get(incbuf) == 0 and pdftext(s):find("recovered", 1, true) ~= nil)

  -- 5. Error in middle of main.tex & recovery
  vim.cmd.buffer(mbuf)
  vim.api.nvim_win_set_cursor(0, { mid_line, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = mbuf })
  vim.wait(450)
  v_err = s.ready.version
  vim.api.nvim_buf_set_lines(mbuf, mid_line - 1, mid_line, false, { "\\badmidmacro secmark17" })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = mbuf })
  vim.wait(5000, function() return s.errors ~= nil end, 10)
  idle(s)
  local mid_diag = vim.diagnostic.get(mbuf)
  check("main middle error keeps last good pages", s.ready.version == v_err and s.errors ~= nil)
  check("main middle diagnostic exact line", mid_diag[1] and mid_diag[1].lnum == mid_line - 1, mid_diag[1] and mid_diag[1].message)
  vim.api.nvim_buf_set_lines(mbuf, mid_line - 1, mid_line, false, { "MIDRECOVER secmark17 here. " .. para })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = mbuf })
  wait_version(s, v_err)
  idle(s)
  check("main middle recovers, refs intact", not s.errors and #vim.diagnostic.get(mbuf) == 0
    and pdftext(s):find("MIDRECOVER", 1, true) ~= nil and not pdftext(s):find("??", 1, true))

  -- 6. Rapid typing burst (12 edits every 25 ms)
  vim.api.nvim_win_set_cursor(0, { end_line, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = mbuf })
  vim.wait(450)
  for k = 1, 12 do
    vim.api.nvim_buf_set_lines(mbuf, end_line - 1, end_line, false, { ("RAPID%d endmark here. "):format(k) .. para })
    vim.api.nvim_exec_autocmds("TextChangedI", { buffer = mbuf })
    vim.wait(25)
  end
  idle(s)
  local rapid_txt = pdftext(s)
  check("rapid typing settles on final edit", not s.errors and rapid_txt:find("RAPID12", 1, true) ~= nil and not rapid_txt:find("??", 1, true))

  -- 7. Optimized output matches a normal stock full pdflatex build of the exact same source!
  local ref_dir = vim.fn.tempname() .. "_ref"
  vim.fn.mkdir(ref_dir .. "/chapters", "p")
  vim.fn.writefile(vim.api.nvim_buf_get_lines(mbuf, 0, -1, false), ref_dir .. "/main.tex")
  vim.fn.writefile(vim.api.nvim_buf_get_lines(incbuf, 0, -1, false), ref_dir .. "/chapters/ch_mid.tex")
  vim.fn.writefile(ch_end_lines, ref_dir .. "/chapters/ch_end.tex")
  for _ = 1, 3 do
    vim.system({ "pdflatex", "-interaction=nonstopmode", "-halt-on-error", "-output-directory=" .. ref_dir, ref_dir .. "/main.tex" },
      { cwd = ref_dir }):wait(30000)
  end
  local ref_pdf = ref_dir .. "/main.pdf"
  local ref_info = vim.fn.system({ "pdfinfo", "-f", "1", "-l", "99999", ref_pdf })
  local ref_pages = 0
  for _ in ref_info:gmatch("Page%s+%d+ size:") do ref_pages = ref_pages + 1 end
  local opt_txt = vim.fn.system({ "pdftotext", s.ready.pdf, "-" })
  local ref_txt = vim.fn.system({ "pdftotext", ref_pdf, "-" })
  check("output page count matches stock full build", #s.ready.pages == ref_pages, (#s.ready.pages .. " vs " .. ref_pages))
  check("output text matches stock full build", opt_txt == ref_txt)

  -- Also verify fast partial SVG matches stock full build SVG byte-for-byte!
  local ref_svg_mid = vim.fn.system({ "pdftocairo", "-svg", "-f", tostring(p_mid), "-l", tostring(p_mid), ref_pdf, "-" })
  local opt_svg_mid = vim.fn.system({ "pdftocairo", "-svg", "-f", tostring(p_mid), "-l", tostring(p_mid), s.ready.pdf, "-" })
  check("settled SVG matches stock full build", opt_svg_mid == ref_svg_mid)

  -- Trigger one more fast edit (same text on end_line to compare fast partial SVG directly against ref_svg_end!)
  local ref_svg_end = vim.fn.system({ "pdftocairo", "-svg", "-f", tostring(p_end), "-l", tostring(p_end), ref_pdf, "-" })
  local cur_end = vim.api.nvim_buf_get_lines(mbuf, end_line - 1, end_line, false)[1]
  v0 = s.ready.version
  vim.api.nvim_buf_set_lines(mbuf, end_line - 1, end_line, false, { cur_end .. " " })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = mbuf })
  wait_version(s, v0)
  -- Strip HTTP status code appended by aget
  local raw_fast_end = aget(("%spage?n=%d&v=%d"):format(s.server.url, p_end, s.ready.version)):gsub("\n%d+$", "")
  check("fast partial SVG matches stock full build", raw_fast_end == ref_svg_end)
  idle(s)

  -- 8. Optimization fallback tests:
  -- 8a) Disabling unembedded fast font map falls back to embedded fast map cleanly
  s.compiler.no_noemb = true
  s.compiler:kill_pool()
  s.compiler:ensure_pool()
  vim.wait(400)
  v0 = s.ready.version
  vim.api.nvim_buf_set_lines(mbuf, end_line - 1, end_line, false, { "NOEMBFALLBACK endmark here. " .. para })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = mbuf })
  check("noemb fallback works", wait_version(s, v0) and aget(("%spage?n=%d&v=%d"):format(s.server.url, p_end, s.ready.version)):find("<svg", 1, true) ~= nil)
  idle(s)
  s.compiler.no_noemb = false

  -- 8b) Disabling empty TEXMFDBS falls back to standard kpathsea search cleanly
  s.compiler.no_fast_dbs = true
  s.compiler:kill_pool()
  s.compiler:ensure_pool()
  vim.wait(400)
  v0 = s.ready.version
  vim.api.nvim_buf_set_lines(mbuf, end_line - 1, end_line, false, { "DBSFALLBACK endmark here. " .. para })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = mbuf })
  check("fast_dbs fallback works", wait_version(s, v0) and aget(("%spage?n=%d&v=%d"):format(s.server.url, p_end, s.ready.version)):find("<svg", 1, true) ~= nil)
  idle(s)
  s.compiler.no_fast_dbs = false

  -- 8c) Disabling warm pool falls back to normal build cleanly
  s.compiler.warm_disabled = true
  s.compiler:kill_pool()
  vim.api.nvim_buf_set_lines(mbuf, start_line - 1, start_line, false, { "FALLBACKOK secmark1 here. " .. para })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = mbuf })
  vim.wait(100)
  idle(s)
  check("fallback to normal build works", not s.errors and pdftext(s):find("FALLBACKOK", 1, true) ~= nil)

  -- 8d) Killing FFI render worker falls back to pdftocairo seamlessly
  if s.renderer and s.renderer.mode == "ffi" then
    s.renderer:_kill_worker()
    s.svg_by_source = {}
    s.ready.svg_cache = {}
    check("renderer fallback to pdftocairo works",
      aget(("%spage?n=1&v=%d"):format(s.server.url, s.ready.version)):find("<svg", 1, true) ~= nil)
  end

  -- 9. Leftover process check: stop right in the middle of rapid edits & warm workers!
  s.compiler.warm_disabled = false
  s.compiler:ensure_pool()
  vim.wait(80)
  local tracked_pids = {}
  for _, w in ipairs(s.compiler.pool) do
    if w.pid then tracked_pids[w.pid] = true end
  end
  if s.renderer and s.renderer.pid then tracked_pids[s.renderer.pid] = true end
  local bdir = s.compiler.dir
  vim.api.nvim_buf_set_lines(mbuf, end_line - 1, end_line, false, { "STOPRACE endmark here. " .. para })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = mbuf })
  vim.wait(10)
  if s.compiler.active_worker and s.compiler.active_worker.pid then
    tracked_pids[s.compiler.active_worker.pid] = true
  end
  P.stop()
  vim.wait(200)
  local alive_pids = {}
  for pid in pairs(tracked_pids) do
    if vim.uv.kill(pid, 0) == 0 then alive_pids[#alive_pids + 1] = pid end
  end
  local ps_out = vim.system({ "ps", "-axo", "pid,command" }, { text = true }):wait(5000).stdout or ""
  local stray = {}
  for line in ps_out:gmatch("[^\n]+") do
    if line:find(bdir, 1, true) and (line:find("pdflatex", 1, true) or line:find("lualatex", 1, true) or line:find("pdftocairo", 1, true) or line:find("render_worker", 1, true)) then
      stray[#stray + 1] = line
    end
  end
  check("no leftover processes after stop", #alive_pids == 0 and #stray == 0,
    (#alive_pids > 0 and ("pids=" .. vim.inspect(alive_pids)) or "") .. (#stray > 0 and (" stray=" .. table.concat(stray, "; ")) or ""))

  -- 10. Cross-restart cache persistence: restarting reuses .fmt, fonts.conf, and tex_dirs without re-dumping!
  local fmt_before = vim.uv.fs_stat(bdir .. "/latexpreview.fmt")
  local cache_before = vim.uv.fs_stat(bdir .. "/lp_cache.json")
  check("disk cache manifest persisted", fmt_before ~= nil and cache_before ~= nil)
  vim.cmd.buffer(mbuf)
  P.start()
  s = P._session()
  idle(s)
  local fmt_after = vim.uv.fs_stat(bdir .. "/latexpreview.fmt")
  check("restart reuses cached .fmt without redumping",
    fmt_before ~= nil and fmt_after ~= nil
    and fmt_before.mtime.sec == fmt_after.mtime.sec and fmt_before.mtime.nsec == fmt_after.mtime.nsec
    and s.compiler.noemb_map_dir ~= nil and s.compiler.empty_dbs_dir ~= nil)
  P.stop()
  vim.wait(100)

  -- 11. Short-doc zero-settle on plain text edits + automatic settle when .aux changes!
  local sdir = vim.fn.tempname() .. "_short_settle"
  vim.fn.mkdir(sdir, "p")
  local smain = sdir .. "/main.tex"
  vim.fn.writefile({
    "\\documentclass{article}",
    "\\usepackage{amsmath,hyperref}",
    "\\begin{document}",
    "\\section{One}\\label{sec:one}",
    "Plain paragraph on page one.",
    "\\end{document}",
  }, smain)
  vim.cmd.edit(vim.fn.fnameescape(smain))
  local sbuf = vim.api.nvim_get_current_buf()
  P.start()
  s = P._session()
  idle(s)
  vim.wait(400)
  local sv0 = s.ready.version
  vim.api.nvim_buf_set_lines(sbuf, 4, 5, false, { "Plain paragraph updated without aux change." })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = sbuf })
  local ok_sv = wait_version(s, sv0)
  local sv_fast = s.ready.version
  local sms_fast = s.ready.ms
  vim.wait(450)
  check("short doc plain edit skips settle",
    ok_sv and sv_fast == sv0 + 1 and s.ready.version == sv_fast and not s.compiler.settle_needed and not s.compiler.no_fast_dbs,
    sms_fast .. " ms")
  vim.api.nvim_buf_set_lines(sbuf, 4, 5, false, { "See~\\ref{sec:two}. \\section{Two}\\label{sec:two}" })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = sbuf })
  wait_version(s, sv_fast)
  idle(s)
  local stxt = pdftext(s)
  check("short doc aux change settles refs", stxt:find("See 2.", 1, true) ~= nil and not stxt:find("??", 1, true))
  P.stop()
  vim.wait(100)

  -- 12. Virtual fonts (Times, Libertine) survive edits, and unknown font files fall back.
  local function small(name, pre, body)
    local d = vim.fn.tempname() .. "_" .. name
    vim.fn.mkdir(d, "p")
    local l = { "\\documentclass{article}" }
    vim.list_extend(l, pre)
    l[#l + 1] = "\\begin{document}"
    vim.list_extend(l, body)
    l[#l + 1] = "\\end{document}"
    vim.fn.writefile(l, d .. "/main.tex")
    vim.cmd.edit(vim.fn.fnameescape(d .. "/main.tex"))
    P.start()
    s = P._session()
    idle(s)
    vim.wait(400)
    return d, #l - 1
  end
  local function type_line(l, text)
    local v = s.ready.version
    vim.api.nvim_buf_set_lines(0, l - 1, l, false, { text })
    vim.api.nvim_exec_autocmds("TextChangedI", { buffer = 0 })
    vim.wait(15000, function() return s.errors or s.ready.version > v end, 5)
    idle(s)
    return not s.errors and s.ready.version > v
  end
  for name, pre in pairs({
    times = { "\\usepackage{mathptmx}", "\\usepackage[T1]{fontenc}" },
    libertine = { "\\usepackage[T1]{fontenc}", "\\usepackage{libertine}" },
  }) do
    local d, l = small(name, pre, { "Hello wombat." })
    check(name .. " edit works", type_line(l, "Edited \\textbf{bold} quokka.") and pdftext(s):find("quokka", 1, true) ~= nil,
      s.errors and s.errors[1].message)
    check(name .. " keeps the fast path", not s.compiler.no_fast_dbs)
    if name == "times" then
      -- Maths fonts first used after the first build must not be replaced by Computer Modern.
      local function fonts() return vim.fn.system({ "pdffonts", s.ready.pdf }) end
      check("new maths fonts are not substituted", type_line(l, "Maths $x^2$ bilby.") and not fonts():find("CMMI", 1, true),
        fonts():match("CMMI%d+"))
      local cc, saved = s.compiler, {}
      cc.no_fast_dbs = false
      for dir in pairs(cc.tex_dirs) do
        if dir:find("/psnfss", 1, true) then saved[dir] = true; cc.tex_dirs[dir] = nil end
      end
      cc._tex_dirs_str = nil
      cc:kill_pool()
      check("substituted font falls back", type_line(l, "Maths $y^3$ potoroo.") and cc.no_fast_dbs == true and not fonts():find("CMMI", 1, true))
      cc.no_fast_dbs = false
      for dir in pairs(saved) do cc.tex_dirs[dir] = true end
      for dir in pairs(s.compiler.tex_dirs) do
        if dir:find("/fonts/vf/", 1, true) then s.compiler.tex_dirs[dir] = nil end
      end
      s.compiler._tex_dirs_str = nil
      s.compiler:kill_pool()
      check("unknown font file falls back", type_line(l, "Fallback numbat.") and s.compiler.no_fast_dbs == true
        and pdftext(s):find("numbat", 1, true) ~= nil)
    end
    P.stop()
    vim.fn.delete(d, "rf")
  end

  -- 13. A float at the start of the body must not move the text (raw and mylatexformat formats).
  local function layout(pdf)
    return (vim.fn.system({ "pdftotext", "-bbox", pdf, "-" }):gsub("<title>.-</title>", ""):gsub("<meta.->", ""))
  end
  local float = { "\\begin{figure}[b]\\centering\\rule{3cm}{2cm}\\caption{C}\\end{figure}", "", "Hello wombat." }
  for _, kind in ipairs({ "raw", "mylatexformat" }) do
    -- Preambles that cannot be dumped directly use mylatexformat; force that here.
    local d, l = small("float_" .. kind, {}, float)
    if kind == "mylatexformat" then
      local C, run = s.compiler, s.compiler.run_tracked
      C.fmt = nil
      C.run_tracked = function(self, cmd, o)
        if vim.tbl_contains(cmd, "-ini") and not vim.tbl_contains(cmd, "mylatexformat.ltx") then return { code = 1 } end
        return run(self, cmd, o)
      end
      C:kill_pool()
    end
    local ok = type_line(l, "Edited quokka.")
    vim.fn.mkdir(d .. "/ref")
    vim.fn.writefile(vim.api.nvim_buf_get_lines(0, 0, -1, false), d .. "/ref/main.tex")
    vim.system({ "pdflatex", "-interaction=batchmode", "main.tex" }, { cwd = d .. "/ref" }):wait(30000)
    check("leading float layout matches stock (" .. kind .. ")",
      ok and s.compiler.fmt.kind == kind and layout(s.ready.pdf) == layout(d .. "/ref/main.pdf"), s.compiler.fmt and s.compiler.fmt.kind)
    P.stop()
    vim.fn.delete(d, "rf")
  end

  vim.fn.delete(sdir, "rf")
  vim.fn.delete(fdir, "rf")
  vim.fn.delete(ref_dir, "rf")
end

print(fails == 0 and "ALL PASSED" or fails .. " FAILED")
os.exit(fails == 0 and 0 or 1)
