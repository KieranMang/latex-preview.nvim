local Compiler = require("latex-preview.compiler")
local Server = require("latex-preview.server")
local M = {}

M.config = {
  engine = "pdflatex",        -- overridden by "% !TEX program = ..." or use of fontspec
  debounce = 150,             -- ms of quiet before compiling
  timeout = 60000,            -- ms before a build is killed
  follow_cursor = false,      -- scroll the preview as the cursor moves
  precompile_preamble = true, -- much faster; pdflatex only
  shell_escape = false,       -- lets documents run programs (minted needs it)
  dark_mode = false,          -- start with dark pages; press d in the browser to switch
  open_cmd = nil,             -- e.g. "open -a Firefox %s"; default browser if nil
}

local ns = vim.api.nvim_create_namespace("latex-preview")
local flash_ns = vim.api.nvim_create_namespace("latex-preview-flash")
local session

function M.setup(opts) M.config = vim.tbl_deep_extend("force", M.config, opts or {}) end

local function warn(msg) vim.notify("latex-preview: " .. msg, vim.log.levels.WARN) end

local function find_main(buf)
  local file = vim.api.nvim_buf_get_name(buf)
  if file == "" then return nil end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for i = 1, math.min(#lines, 20) do
    local r = lines[i]:match("^%s*%%%s*!%s*[Tt][Ee][Xx]%s+root%s*=%s*(.-)%s*$")
    if r then return r:sub(1, 1) == "/" and r or vim.fs.joinpath(vim.fs.dirname(file), r) end
  end
  for _, l in ipairs(lines) do
    if l:match("^%s*\\documentclass") then return file end
  end
  local vt = vim.b[buf].vimtex
  if type(vt) == "table" and vt.tex and vt.tex ~= "" then return vt.tex end
end

local function open_browser(url)
  local c = M.config.open_cmd
  if not c then return vim.ui.open(url) end
  vim.system({ "sh", "-c", (c:gsub("%%s", function() return vim.fn.shellescape(url) end)) }, { detach = true })
end

local function show_errors(errs)
  vim.diagnostic.reset(ns)
  local by_buf = {}
  for _, e in ipairs(errs) do
    local b = vim.fn.bufnr("^" .. vim.fn.escape(e.file, "\\*?[]{},") .. "$")
    if b > 0 and vim.api.nvim_buf_is_loaded(b) then
      by_buf[b] = by_buf[b] or {}
      local last = vim.api.nvim_buf_line_count(b)
      table.insert(by_buf[b], { lnum = math.min(e.line, last) - 1, col = 0, message = e.message, source = "latex-preview" })
    end
  end
  for b, d in pairs(by_buf) do vim.diagnostic.set(ns, b, d) end
end

local function serve_page(s, args, reply)
  local r, n = s.ready, tonumber(args.n)
  if not r or not n or n % 1 ~= 0 or not r.pages[n] then return reply(404, "text/plain", "no such page") end
  vim.system({ "pdftocairo", "-svg", "-f", tostring(n), "-l", tostring(n), r.pdf, "-" }, {}, vim.schedule_wrap(function(o)
    if o.code ~= 0 then return reply(500, "text/plain", o.stderr or "") end
    reply(200, "image/svg+xml", o.stdout)
  end))
end

-- SyncTeX only knows lines. Use the clicked word and its neighbours to find
-- the column, which matters when a paragraph is one long line.
local function clicked_words(html, x, y)
  local words, hit, box = {}, nil, nil
  for x0, y0, x1, y1, w in html:gmatch('<word xMin="([%d.-]+)" yMin="([%d.-]+)" xMax="([%d.-]+)" yMax="([%d.-]+)">(.-)</word>') do
    words[#words + 1] = w:gsub("&%w+;", ""):match("[%w\128-\255]+") or ""
    x0, y0, x1, y1 = tonumber(x0), tonumber(y0), tonumber(x1), tonumber(y1)
    if x >= x0 - 1 and x <= x1 + 1 and y >= y0 and y <= y1 then
      hit, box = #words, { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
    end
  end
  if hit then return box, words[hit], words[hit - 1] or "", words[hit + 1] or "" end
end

local function flash(buf, row, col, len)
  vim.api.nvim_buf_clear_namespace(buf, flash_ns, 0, -1)
  local id = vim.api.nvim_buf_set_extmark(buf, flash_ns, row - 1, col,
    { end_col = col + len, hl_group = "LatexPreviewFlash", priority = 250 })
  vim.defer_fn(function()
    if vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_del_extmark(buf, flash_ns, id) end
  end, 600)
end

local function locate(lines, line, word, prev, nxt)
  local best, bl, bc = -math.huge, line, nil
  for l = math.max(1, line - 3), math.min(#lines, line + 3) do
    local text, from = lines[l], 1
    while true do
      local a, b = text:find(word, from, true)
      if not a then break end
      local score = -math.abs(l - line)
      if not text:sub(a - 1, a - 1):match("%w") and not text:sub(b + 1, b + 1):match("%w") then score = score + 4 end
      if prev ~= "" and text:sub(math.max(1, a - #prev - 12), a - 1):find(prev, 1, true) then score = score + 5 end
      if nxt ~= "" and text:sub(b + 1, b + #nxt + 12):find(nxt, 1, true) then score = score + 5 end
      if score > best then best, bl, bc = score, l, a - 1 end
      from = b + 1
    end
  end
  return bl, bc
end

local function jump(s, args)
  local r = s.ready
  local n, x, y = tonumber(args.n), tonumber(args.x), tonumber(args.y)
  if not (r and n and x and y and r.pages[n]) then return end
  coroutine.wrap(function()
    local t = Compiler.run({ "pdftotext", "-bbox", "-f", tostring(n), "-l", tostring(n), r.pdf, "-" }, { text = true })
    if session ~= s then return end
    local box, word, prev, nxt = clicked_words(t.stdout or "", x, y)
    if box then
      box.page = n
      s.server:broadcast("flash", box)
    end
    local o = Compiler.run({ "synctex", "edit", "-o", ("%d:%.2f:%.2f:%s"):format(n, x, y, r.pdf) }, { text = true })
    local input, line = (o.stdout or ""):match("Input:([^\n]+)\n"), (o.stdout or ""):match("\nLine:(%d+)")
    if not input or not line then return end
    if session ~= s then return end
    local file = s.compiler:to_source(input)
    if not vim.uv.fs_stat(file) then return end
    local buf = vim.fn.bufadd(file)
    vim.fn.bufload(buf)
    vim.bo[buf].buflisted = true
    local win = vim.fn.win_findbuf(buf)[1]
    if not win then
      win = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_get_config(win).relative ~= "" or vim.bo[vim.api.nvim_win_get_buf(win)].buftype ~= "" then
        for _, w in ipairs(vim.api.nvim_list_wins()) do
          local b = vim.api.nvim_win_get_buf(w)
          if vim.api.nvim_win_get_config(w).relative == "" and vim.bo[b].buftype == "" then win = w break end
        end
      end
    end
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local row, col = math.max(1, math.min(tonumber(line), #lines)), nil
    if word and word ~= "" then row, col = locate(lines, row, word, prev, nxt) end
    vim.api.nvim_set_current_win(win)
    vim.cmd("normal! m'")
    vim.api.nvim_win_set_buf(win, buf)
    vim.api.nvim_win_set_cursor(win, { row, col or #lines[row]:match("^%s*") })
    vim.cmd("normal! zvzz")
    -- Math and generated text have no matching word, so flash the whole line.
    local indent = #lines[row]:match("^%s*")
    if col then flash(buf, row, col, #word) else flash(buf, row, indent, #lines[row] - indent) end
  end)()
end

local function forward(s)
  local r, file = s.ready, vim.api.nvim_buf_get_name(0)
  if not r or file == "" or vim.bo.buftype ~= "" then return end
  local pos = vim.api.nvim_win_get_cursor(0)
  local arg = ("%d:%d:%s"):format(pos[1], pos[2] + 1, s.compiler:to_build(file))
  vim.system({ "synctex", "view", "-i", arg, "-o", r.pdf }, { text = true }, vim.schedule_wrap(function(o)
    local out = o.stdout or ""
    local page, y, h = out:match("\nPage:(%d+)"), out:match("\nv:([%d.-]+)"), out:match("\nH:([%d.-]+)")
    if page and y and session == s then
      s.server:broadcast("scroll", { page = tonumber(page), y = tonumber(y), h = tonumber(h) or 10 })
    end
  end))
end

function M.stop()
  local s = session
  if not s then return end
  session = nil
  s.server:broadcast("stop", {})
  vim.api.nvim_del_augroup_by_id(s.group)
  s.timer:close()
  s.follow_timer:close()
  s.compiler:stop()
  s.server:stop()
  vim.diagnostic.reset(ns)
end

function M.start()
  local main = find_main(vim.api.nvim_get_current_buf())
  if not main or not vim.uv.fs_stat(main) then
    return warn("no main file found. Save the file, or add '% !TEX root = main.tex' at the top.")
  end
  for _, exe in ipairs({ "pdftocairo", "pdfinfo", "pdftotext", "synctex" }) do
    if vim.fn.executable(exe) == 0 then return warn(exe .. " is not on PATH") end
  end
  if session then
    if session.compiler.main == vim.fs.normalize(vim.uv.fs_realpath(main)) then return open_browser(session.server.url) end
    M.stop()
  end

  local s = { follow = M.config.follow_cursor, dark = M.config.dark_mode, timer = vim.uv.new_timer(), follow_timer = vim.uv.new_timer() }
  session = s
  s.compiler = Compiler.new(main, M.config, {
    ready = function(r)
      if session ~= s then return end
      s.ready, s.errors = r, nil
      vim.diagnostic.reset(ns)
      s.server:broadcast("ready", { version = r.version, pages = r.pages, ms = r.ms })
    end,
    failed = function(errs)
      if session ~= s then return end
      s.errors = errs
      show_errors(errs)
      s.server:broadcast("failed", errs)
    end,
  })
  s.server = Server.new(function(path, args, reply)
    if path == "connected" then
      reply("dark", { on = s.dark })
      if s.ready then reply("ready", { version = s.ready.version, pages = s.ready.pages, ms = s.ready.ms }) end
      if s.errors then reply("failed", s.errors) end
    elseif path == "" then
      local f = assert(io.open(vim.api.nvim_get_runtime_file("lua/latex-preview/page.html", false)[1], "rb"))
      local html = f:read("*a")
      f:close()
      if s.dark then html = html:gsub("<html ", '<html class="dark" ', 1) end
      reply(200, "text/html; charset=utf-8", html)
    elseif path == "page" then
      serve_page(s, args, reply)
    elseif path == "dark" then
      reply(200, "text/plain", "ok")
      M.toggle_dark()
    elseif path == "jump" then
      reply(200, "text/plain", "ok")
      jump(s, args)
    else
      reply(404, "text/plain", "not found")
    end
  end)

  vim.api.nvim_set_hl(0, "LatexPreviewFlash", { link = "IncSearch", default = true })
  s.group = vim.api.nvim_create_augroup("LatexPreview", { clear = true })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP", "BufWritePost" }, {
    group = s.group,
    callback = function(a)
      local name = vim.api.nvim_buf_get_name(a.buf)
      if vim.bo[a.buf].buftype ~= "" or name == "" then return end
      if not s.compiler:contains(vim.uv.fs_realpath(name) or name) then return end
      s.timer:start(M.config.debounce, 0, vim.schedule_wrap(function() s.compiler:request() end))
    end,
  })
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    group = s.group,
    callback = function()
      if not s.follow then return end
      s.follow_timer:start(120, 0, vim.schedule_wrap(function()
        if session == s and s.follow then forward(s) end
      end))
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", { group = s.group, callback = M.stop })
  s.compiler:request()
  open_browser(s.server.url)
end

function M.sync()
  if session then forward(session) else warn("preview is not running") end
end

function M.toggle_follow()
  if not session then return warn("preview is not running") end
  session.follow = not session.follow
  vim.notify("latex-preview: follow cursor " .. (session.follow and "on" or "off"))
end

-- The state lives here, not in the page, so that reloading keeps it.
function M.toggle_dark()
  if not session then return warn("preview is not running") end
  session.dark = not session.dark
  session.server:broadcast("dark", { on = session.dark })
end

function M._session() return session end

return M
