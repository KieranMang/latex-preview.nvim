local Compiler = require("latex-preview.compiler")
local Renderer = require("latex-preview.renderer")
local Server = require("latex-preview.server")
local M = {}

M.config = {
  engine = "pdflatex",        -- overridden by "% !TEX program = ..." or use of fontspec
  debounce = 15,              -- ms of quiet before compiling
  timeout = 60000,            -- ms before a build is killed
  follow_cursor = false,      -- scroll the preview as the cursor moves
  precompile_preamble = true, -- much faster; pdflatex only
  shell_escape = false,       -- lets documents run programs (minted needs it)
  dark_mode = false,          -- start with dark pages; press d in the browser to switch
  show_status = true,         -- the box in the bottom right corner of the preview
  show_warnings = true,       -- LaTeX errors in that box; Neovim diagnostics are not affected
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

-- Positions the browser cannot keep itself, because the address changes every time:
-- the page, scroll and zoom of each document, and the place of the app window.
local VIEW, WINDOW = { "page", "x", "y", "zoom" }, { "x", "y", "w", "h" }

local function window_file() return vim.fn.stdpath("cache") .. "/latex-preview/window.json" end

local function numbers(t, keys)
  local out = {}
  for _, k in ipairs(keys) do
    out[k] = tonumber(t[k])
    if not out[k] or out[k] ~= out[k] or math.abs(out[k]) > 1e6 then return nil end
  end
  return out
end

local function load_position(path, keys)
  local f = io.open(path, "rb")
  if not f then return nil end
  local ok, v = pcall(vim.json.decode, f:read("*a"))
  f:close()
  return ok and type(v) == "table" and numbers(v, keys) or nil
end

local function save_position(path, keys, args)
  local v = numbers(args, keys)
  local f = v and io.open(path, "wb")
  if f then
    f:write(vim.json.encode(v))
    f:close()
  end
  return v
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

local function page_source(r, n)
  if r.page_sources and r.page_sources[n] then return r.page_sources[n] end
  return { pdf = r.pdf, page = n, synctex_offset = 0, main_build_path = r.main_build_path }
end

local function prune_svg_cache(s, r)
  local live_pdfs = { [r.pdf] = true }
  if r.patch and r.patch.pdf then live_pdfs[r.patch.pdf] = true end
  for k in pairs(s.svg_by_source) do
    local pdf = k:match("^(.*):%d+$")
    if not live_pdfs[pdf] then s.svg_by_source[k] = nil end
  end
end

local function render_page(s, r, n, cb)
  if not r or not r.pages[n] then
    if cb then cb(404, "text/plain", "no such page") end
    return
  end
  r.svg_cache = r.svg_cache or {}
  local entry = r.svg_cache[n]
  if entry then
    if entry.svg then
      if cb then cb(200, "image/svg+xml", entry.svg) end
      return
    elseif entry.err then
      if cb then cb(500, "text/plain", entry.err) end
      return
    else
      if cb then entry.waiters[#entry.waiters + 1] = cb end
      return
    end
  end

  local src = page_source(r, n)
  local key = src.pdf .. ":" .. src.page
  local cached = s.svg_by_source[key]
  if cached then
    r.svg_cache[n] = { svg = cached }
    if cb then cb(200, "image/svg+xml", cached) end
    return
  end

  entry = { waiters = cb and { cb } or {} }
  r.svg_cache[n] = entry
  s.renderer:render(src.pdf, src.page, function(ok, out)
    local waiters = entry.waiters or {}
    entry.waiters = nil
    if not ok then
      entry.err = out or ""
      for _, fn in ipairs(waiters) do fn(500, "text/plain", entry.err) end
    else
      entry.svg = out
      if session == s then s.svg_by_source[key] = out end
      for _, fn in ipairs(waiters) do fn(200, "image/svg+xml", out) end
    end
  end)
end

local function serve_page(s, args, reply)
  local r, n = s.ready, tonumber(args.n)
  if not r or not n or n % 1 ~= 0 or not r.pages[n] then return reply(404, "text/plain", "no such page") end
  s.last_page = n
  render_page(s, r, n, reply)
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
  local src = page_source(r, n)
  coroutine.wrap(function()
    local popts = { text = true }
    if s.compiler.fonts_conf then popts.env = { FONTCONFIG_FILE = s.compiler.fonts_conf } end
    local t = Compiler.run({ "pdftotext", "-bbox", "-f", tostring(src.page), "-l", tostring(src.page), src.pdf, "-" }, popts)
    if session ~= s then return end
    local box, word, prev, nxt = clicked_words(t.stdout or "", x, y)
    if box then
      box.page = n
      s.server:broadcast("flash", box)
    end
    local o = Compiler.run({ "synctex", "edit", "-o", ("%d:%.2f:%.2f:%s"):format(src.page, x, y, src.pdf) }, { text = true })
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
  local function query(pdf, main_bp, sub_map, offset, fallback)
    local arg = ("%d:%d:%s"):format(pos[1], pos[2] + 1, s.compiler:to_build(file, main_bp, sub_map))
    vim.system({ "synctex", "view", "-i", arg, "-o", pdf }, { text = true }, vim.schedule_wrap(function(o)
      if session ~= s then return end
      local out = o.stdout or ""
      local page, y, h = out:match("\nPage:(%d+)"), out:match("\nv:([%d.-]+)"), out:match("\nH:([%d.-]+)")
      if page and y then
        s.server:broadcast("scroll", { page = tonumber(page) + offset, y = tonumber(y), h = tonumber(h) or 10 })
      elseif fallback then
        fallback()
      end
    end))
  end
  if r.patch and r.patch.pdf then
    query(r.patch.pdf, r.patch.main_build_path, r.patch.sub_build_map, r.patch.synctex_offset, function()
      query(r.pdf, r.main_build_path, nil, 0)
    end)
  else
    query(r.pdf, r.main_build_path, nil, 0)
  end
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
  if s.renderer then s.renderer:stop() end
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

  local s = {
    follow = M.config.follow_cursor,
    dark = M.config.dark_mode,
    status = M.config.show_status,
    warnings = M.config.show_warnings,
    timer = vim.uv.new_timer(),
    follow_timer = vim.uv.new_timer(),
    svg_by_source = {},
  }
  session = s
  s.compiler = Compiler.new(main, M.config, {
    ready = function(r)
      if session ~= s then return end
      s.ready, s.errors = r, nil
      vim.diagnostic.reset(ns)
      prune_svg_cache(s, r)
      -- Eagerly pre-render the edited page (and last viewed page if different)
      -- and push the finished SVG directly over SSE to skip an HTTP round-trip.
      local eager, pushed = {}, {}
      if r.edit_page and r.pages[r.edit_page] then eager[r.edit_page] = true end
      if s.last_page and r.pages[s.last_page] then eager[s.last_page] = true end
      for pg in pairs(eager) do pushed[#pushed + 1] = pg end
      s.server:broadcast("ready", { version = r.version, pages = r.pages, ms = r.ms, pushed = pushed, settle = r.settle })
      for _, pg in ipairs(pushed) do
        render_page(s, r, pg, function(code, _, body)
          if code == 200 and session == s and s.ready == r then
            s.server:broadcast_page(r.version, pg, body)
          end
        end)
      end
    end,
    fontconfig = function(path, sig)
      if session == s and s.renderer then
        s.renderer:set_fontconfig(path, sig)
      end
    end,
    failed = function(errs)
      if session ~= s then return end
      s.errors = errs
      show_errors(errs)
      s.server:broadcast("failed", errs)
    end,
  })
  s.view = load_position(s.compiler.dir .. "/view.json", VIEW)
  s.last_page = s.view and s.view.page
  s.renderer = Renderer.new(s.compiler.dir, s.compiler.fonts_conf)
  s.server = Server.new(function(path, args, reply)
    if path == "connected" then
      reply("dark", { on = s.dark })
      reply("display", { status = s.status, warnings = s.warnings })
      local window = load_position(window_file(), WINDOW)
      if window then reply("window", window) end
      if s.view then reply("view", s.view) end
      if s.ready then reply("ready", { version = s.ready.version, pages = s.ready.pages, ms = s.ready.ms }) end
      if s.errors then reply("failed", s.errors) end
    elseif path == "" then
      local f = assert(io.open(vim.api.nvim_get_runtime_file("lua/latex-preview/page.html", false)[1], "rb"))
      local html = f:read("*a")
      f:close()
      -- Set these before the first paint, so that nothing flashes.
      local class = {}
      if s.dark then class[#class + 1] = "dark" end
      if not s.status then class[#class + 1] = "no-status" end
      if #class > 0 then html = html:gsub("<html ", ('<html class="%s" '):format(table.concat(class, " ")), 1) end
      reply(200, "text/html; charset=utf-8", html)
    elseif path == "page" then
      serve_page(s, args, reply)
    elseif path == "dark" then
      reply(200, "text/plain", "ok")
      M.toggle_dark()
    elseif path == "view" then
      s.view = save_position(s.compiler.dir .. "/view.json", VIEW, args) or s.view
      reply(200, "text/plain", "ok")
    elseif path == "window" then
      save_position(window_file(), WINDOW, args)
      reply(200, "text/plain", "ok")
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
      local real_path = vim.uv.fs_realpath(name) or name
      if not s.compiler:contains(real_path) then return end
      local line
      if vim.api.nvim_get_current_buf() == a.buf then
        line = vim.api.nvim_win_get_cursor(0)[1]
      end
      if a.event == "BufWritePost" then s.compiler:bump_overlay_seq() end
      s.compiler:note_edit(real_path, line)
      local delay = M.config.debounce or 0
      local now = vim.uv.hrtime()
      local quiet = not s.last_trigger_ns or ((now - s.last_trigger_ns) / 1e6 >= delay)
      local idle_for_fast = (not s.compiler.busy) or s.compiler.waiting_settle or s.compiler.settling
      -- Leading-edge trigger when idle (or only settling) so single edits and normal-cadence
      -- typing pay 0 ms debounce wait; rapid bursts coalesce on the trailing edge.
      if delay <= 0 or (quiet and idle_for_fast and s.compiler:can_use_fast()) then
        s.timer:stop()
        s.last_trigger_ns = now
        s.compiler:request()
      else
        s.timer:start(delay, 0, vim.schedule_wrap(function()
          if session == s then
            s.last_trigger_ns = vim.uv.hrtime()
            s.compiler:request()
          end
        end))
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "BufEnter" }, {
    group = s.group,
    callback = function(a)
      local name = vim.api.nvim_buf_get_name(a.buf)
      if name ~= "" and vim.bo[a.buf].buftype == "" and vim.api.nvim_get_current_buf() == a.buf then
        s.compiler:note_cursor(vim.uv.fs_realpath(name) or name, vim.api.nvim_win_get_cursor(0)[1])
      end
      if not s.follow then return end
      s.follow_timer:start(120, 0, vim.schedule_wrap(function()
        if session == s and s.follow then forward(s) end
      end))
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", { group = s.group, callback = M.stop })
  local cur_name = vim.api.nvim_buf_get_name(0)
  if cur_name ~= "" then
    s.compiler:note_cursor(vim.uv.fs_realpath(cur_name) or cur_name, vim.api.nvim_win_get_cursor(0)[1])
  end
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

local function toggle_display(key, label)
  if not session then return warn("preview is not running") end
  session[key] = not session[key]
  session.server:broadcast("display", { status = session.status, warnings = session.warnings })
  vim.notify(("latex-preview: %s %s"):format(label, session[key] and "on" or "off"))
end

function M.toggle_status() toggle_display("status", "status box") end
function M.toggle_warnings() toggle_display("warnings", "warnings in the preview") end

function M._session() return session end

return M
