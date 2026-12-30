-- Compiles unsaved buffers in a private build directory. The project directory
-- is TeX's working directory, so relative paths behave as usual, but all output
-- goes to the build directory.
--
-- For pdfLaTeX with precompiled preambles, maintains a pool of pre-warmed
-- pdflatex workers paused on stdin after loading the format, font map, and
-- document prefix so edits render in ~15-30 ms, with a cancellable background
-- settle pass for long documents or auxiliary-file changes.
local uv = vim.uv
local Fast = require("latex-preview.fast")
local C = {}
C.__index = C

local AUX = { "aux", "toc", "lof", "lot", "out", "nav", "snm", "bcf" }
local SHORT_DOC_PAGES = 6
local SETTLE_DELAY_MS = 250
local IDLE_TRIM_MS = 30000

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function write(path, data)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "wb"))
  f:write(data)
  f:close()
end

local function stamp(path)
  local s = uv.fs_stat(path)
  return s and (s.mtime.sec .. "." .. s.mtime.nsec .. ":" .. s.size) or "none"
end

local function real(path) return vim.fs.normalize(uv.fs_realpath(path) or path) end

local function close_timer(t)
  if t and not t:is_closing() then t:stop(); t:close() end
end

local function hash_aux(aux)
  local parts = {}
  for k, v in vim.spairs(aux or {}) do
    parts[#parts + 1] = k .. "\0" .. (v or "")
  end
  return vim.fn.sha256(table.concat(parts, "\0\0"))
end

-- Must be called from a coroutine.
local function run(cmd, opts, on_handle)
  local co = coroutine.running()
  local ok, handle = pcall(vim.system, cmd, opts, vim.schedule_wrap(function(r)
    if on_handle then on_handle(nil) end
    local good, e = coroutine.resume(co, r)
    if not good then vim.notify("latex-preview: " .. tostring(e), vim.log.levels.ERROR) end
  end))
  if not ok then
    if on_handle then on_handle(nil) end
    return { code = 127, stdout = "", stderr = tostring(handle) }
  end
  if on_handle then on_handle(handle) end
  return coroutine.yield()
end
C.run = run

function C.new(main, opts, cb)
  local self = setmetatable({}, C)
  self.main = real(main)
  self.root = vim.fs.dirname(self.main)
  -- TeX handles spaces in job names badly, so the build copy never has any.
  self.name = vim.fs.basename(self.main):gsub("%s", "_")
  self.job = self.name:gsub("%.[^.]*$", "")
  local dir = vim.fn.stdpath("cache") .. "/latex-preview/" .. vim.fn.sha256(self.main):sub(1, 16)
  vim.fn.mkdir(dir, "p")
  self.dir = real(dir)
  self.opts, self.cb = opts, cb
  self.overlay, self.good, self.version = {}, {}, 0
  self.subdirs = {}
  self.pool = {}
  self.worker_seq = 0
  self.fmt_seq = 0
  self.overlay_seq = 0
  self.written_overlay = {}
  self.engine = opts.engine or "pdflatex"
  self.fonts = {}
  self.pfb_paths = {}
  self.tex_dirs = {}
  self.tikz_boxes = {}
  self.bad_splits = {}
  self.version_wdirs = {}
  self.settle_timer = uv.new_timer()
  self.idle_timer = uv.new_timer()
  self.cursor_timer = uv.new_timer()
  self.pool_timer = uv.new_timer()

  -- Restore persisted .fmt metadata, font maps, and TeX dirs across Neovim restarts.
  local cached = Fast.load_cache(self.dir)
  if cached then
    if cached.fmt and cached.fmt.hash and uv.fs_stat(self.dir .. "/latexpreview.fmt") then
      self.fmt_seq = 1
      self.fmt = {
        hash = cached.fmt.hash,
        seq = self.fmt_seq,
        ok = true,
        deps = cached.fmt.deps or {},
        kind = cached.fmt.kind or "raw",
        begin_line = cached.fmt.begin_line,
        overlay_seq = -1, -- force one dep check on first use
        path = self.dir .. "/latexpreview",
      }
    end
    if type(cached.fonts) == "table" then self.fonts = cached.fonts end
    if type(cached.pfb_paths) == "table" then self.pfb_paths = cached.pfb_paths end
    if type(cached.tex_dirs) == "table" then self.tex_dirs = cached.tex_dirs end
    if type(cached.tikz_boxes) == "table" then self.tikz_boxes = cached.tikz_boxes end
    if uv.fs_stat(self.dir .. "/fontmap/pdftex.map") then
      self.fast_map_dir = self.dir .. "/fontmap"
    end
    if uv.fs_stat(self.dir .. "/fontmap/noemb/pdftex.map") and uv.fs_stat(self.dir .. "/fontmap/fonts.conf") then
      self.noemb_map_dir = self.dir .. "/fontmap/noemb"
      self.fonts_conf = self.dir .. "/fontmap/fonts.conf"
      local fc_raw = read(self.fonts_conf)
      self.fonts_conf_sig = fc_raw and vim.fn.sha256(fc_raw) or stamp(self.fonts_conf)
    end
    if next(self.tex_dirs) then
      self.empty_dbs_dir = Fast.ensure_empty_dbs(self.dir)
    end
  end

  -- Clean up any leftover w<id> directories from an earlier crashed session.
  for name, kind in vim.fs.dir(self.dir, { depth = 1 }) do
    if kind == "directory" and name:match("^w%d+$") then
      Fast.remove_dir(self.dir .. "/" .. name)
    end
  end

  -- \include writes chapter/foo.aux, so the subdirectories have to exist.
  local seen_sub = {}
  for path in vim.fs.dir(self.root, { depth = 4, skip = function(d) return not d:match("^%.") end }) do
    if path:match("%.tex$") then
      local sub = vim.fs.dirname(path)
      if sub ~= "." and not seen_sub[sub] then
        seen_sub[sub] = true
        self.subdirs[#self.subdirs + 1] = sub
      end
      vim.fn.mkdir(vim.fs.dirname(self.dir .. "/" .. path), "p")
    end
  end
  return self
end

function C:path(ext) return self.dir .. "/" .. self.job .. "." .. ext end

function C:contains(path)
  path = vim.fs.normalize(path)
  return path:sub(1, #self.root + 1) == self.root .. "/"
end

function C:to_build(path, main_build_path, sub_build_map)
  path = real(path)
  if sub_build_map and sub_build_map[path] then return sub_build_map[path] end
  if path == self.main then
    return main_build_path or (self.base and self.base.main_build_path) or (self.dir .. "/" .. self.name)
  end
  if not self:contains(path) then return path end
  local rel = path:sub(#self.root + 2)
  return self.overlay[rel] and (self.dir .. "/" .. rel) or path
end

function C:to_source(path)
  if path:sub(1, 1) ~= "/" then path = self.root .. "/" .. path end
  path = vim.fs.normalize((path:gsub("/%./", "/")))
  if path == self.dir .. "/" .. self.name then return self.main end
  if path:sub(1, #self.dir + 1) == self.dir .. "/" then
    local rel = path:sub(#self.dir + 2)
    if rel == "body/" .. self.name then return self.main end
    local inc_rel = rel:match("^w%d+/inc_body/(.+)$")
    if inc_rel then return self.root .. "/" .. inc_rel end
    local wrel = rel:match("^w%d+/(.+)$")
    if wrel then
      if wrel == "body/" .. self.name or wrel == "lp_prefix.tex" or wrel == "lp_sub_prefix.tex" or wrel == self.name then
        return self.main
      end
      return self.root .. "/" .. wrel
    end
    return self.root .. "/" .. rel
  end
  return path
end

function C:bump_overlay_seq()
  self.overlay_seq = self.overlay_seq + 1
end

-- Copy unsaved buffers into the build directory, where TeX looks first.
-- Caches written contents in memory so hot edits perform zero disk reads.
function C:sync_buffers()
  local wanted, main_text = {}, nil
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(b)
    if name ~= "" and vim.api.nvim_buf_is_loaded(b) and vim.bo[b].buftype == "" then
      name = real(name)
      if name == self.main or (vim.bo[b].modified and self:contains(name)) then
        local text = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n") .. "\n"
        if name == self.main then main_text = text else wanted[name:sub(#self.root + 2)] = text end
      end
    end
  end
  main_text = main_text or read(self.main) or ""
  for rel in pairs(self.overlay) do
    if not wanted[rel] then
      os.remove(self.dir .. "/" .. rel)
      self.written_overlay[rel] = nil
      self.overlay_seq = self.overlay_seq + 1
    end
  end
  self.overlay = {}
  for rel, text in pairs(wanted) do
    self.overlay[rel] = true
    if self.written_overlay[rel] ~= text then
      write(self.dir .. "/" .. rel, text)
      self.written_overlay[rel] = text
      self.overlay_seq = self.overlay_seq + 1
    end
  end
  if self.written_main ~= main_text then
    write(self.dir .. "/" .. self.name, main_text)
    self.written_main = main_text
  end
  return main_text
end

local function engine_for(text, default)
  local magic = text:match("%%%s*!%s*[Tt][Ee][Xx]%s+[%w%-]*%s*program%s*=%s*([%w]+)")
  if magic then
    magic = magic:lower()
    if magic == "pdflatex" or magic == "lualatex" or magic == "xelatex" then return magic end
  end
  if text:find("{fontspec}", 1, true) or text:find("{unicode-math}", 1, true) then return "lualatex" end
  return default
end

function C:tex_dirs_string()
  if not self._tex_dirs_str then
    local arr = {}
    for d in vim.spairs(self.tex_dirs) do arr[#arr + 1] = d end
    self._tex_dirs_str = table.concat(arr, ":")
  end
  return self._tex_dirs_str
end

function C:env_overrides(tool, map_mode, use_fast_dbs)
  local function search(var) return self.dir .. ":" .. self.root .. ":" .. (vim.env[var] or "") .. ":" end
  local use_noemb = (map_mode == "noemb" and self.noemb_map_dir ~= nil and not self.no_noemb)
  local use_fast = ((map_mode == "fast" or map_mode == true or map_mode == "noemb")
    and self.fast_map_dir ~= nil and not self.no_fast_map)
  local map_dir = use_noemb and self.noemb_map_dir or (use_fast and self.fast_map_dir or nil)

  if use_fast_dbs and self.empty_dbs_dir and next(self.tex_dirs) and not self.no_fast_dbs then
    local dl = self:tex_dirs_string()
    return {
      TEXMFDBS = self.empty_dbs_dir,
      TEXFORMATS = self.dir,
      TEXINPUTS = self.dir .. ":" .. self.root .. ":" .. dl,
      TFMFONTS = dl,
      VFFONTS = dl,
      T1FONTS = dl,
      ENCFONTS = (use_noemb and (self.noemb_map_dir .. ":") or "") .. dl,
      TEXFONTMAPS = (map_dir and (map_dir .. ":") or "") .. dl,
      BIBINPUTS = search("BIBINPUTS"),
      BSTINPUTS = search("BSTINPUTS"),
      max_print_line = "10000",
    }
  end

  local env = {
    TEXINPUTS = search("TEXINPUTS"),
    BIBINPUTS = search("BIBINPUTS"),
    BSTINPUTS = search("BSTINPUTS"),
    TEXFORMATS = self.dir .. ":" .. (vim.env.TEXFORMATS or "") .. ":",
    max_print_line = "10000",
    openout_any = tool and "a" or nil, -- bibtex is given an absolute path
  }
  if map_dir then
    env.TEXFONTMAPS = map_dir .. ":" .. (vim.env.TEXFONTMAPS or "") .. ":"
  end
  if use_noemb then
    env.ENCFONTS = self.noemb_map_dir .. ":" .. (vim.env.ENCFONTS or "") .. ":"
  end
  return env
end

function C:sysopts(tool, map_mode, use_fast_dbs)
  return {
    cwd = self.root,
    text = false,
    timeout = self.opts.timeout,
    env = self:env_overrides(tool, map_mode, use_fast_dbs),
  }
end

function C:run_tracked(cmd, opts)
  return run(cmd, opts, function(h) self.active_proc = h end)
end

-- \dump leaves an empty box and a \vfill in LaTeX's \@holdpg, which the first
-- float would release onto the page. Void it whenever the format is loaded.
local CLEAR_HELD_PAGE = [[\everyjob\expandafter{\the\everyjob\global\setbox\csname @holdpg\endcsname\box\csname voidb@x\endcsname}]]

-- Dump the preamble to a .fmt so that packages are not reloaded on every edit.
function C:format(text, engine, parsed_in, diff_line)
  if not self.opts.precompile_preamble or engine ~= "pdflatex" then return nil end
  local f = self.fmt
  -- Fast path: if we already know the edit was strictly after \begin{document}
  -- and no overlay files changed since last check, skip SHA-256 and dep statting.
  if f and f.ok and f.begin_line and diff_line and diff_line > f.begin_line and f.overlay_seq == self.overlay_seq then
    return f
  end

  local parsed = parsed_in or self:get_parsed(text)
  local preamble = parsed.preamble
  if not preamble then return nil end
  local hash = vim.fn.sha256(CLEAR_HELD_PAGE .. preamble) -- also retires formats dumped without it
  if f and f.hash == hash then
    local fresh = true
    for path, s in pairs(f.deps) do
      -- An unsaved copy may have appeared, or gone, since the dump.
      if stamp(self:to_build(self:to_source(path))) ~= s then fresh = false break end
    end
    if fresh then
      f.begin_line = parsed.begin_line
      f.overlay_seq = self.overlay_seq
      return f.ok and f or nil
    end
  end

  -- Preamble changed: existing warm workers loaded the old format.
  self:kill_pool()
  self.bad_splits = {}

  local pre_path = self.dir .. "/lp_preamble.tex"
  write(pre_path, preamble .. "\n" .. CLEAR_HELD_PAGE .. "\n\\dump\n")
  local pre_arg = pre_path:find("%s") and ('"' .. pre_path .. '"') or pre_path
  local r = self:run_tracked({
    "pdflatex", "-ini", "-interaction=nonstopmode", "-halt-on-error", "-recorder",
    "-output-directory=" .. self.dir, "-jobname=latexpreview", "&pdflatex", pre_arg,
  }, self:sysopts())
  if self.stopped then return nil end

  local kind = "raw"
  if r.code ~= 0 then
    -- Fallback to mylatexformat.ltx for preambles that rely on its hooks.
    r = self:run_tracked({
      "pdflatex", "-ini", "-interaction=nonstopmode", "-halt-on-error", "-recorder",
      "-output-directory=" .. self.dir, "-jobname=latexpreview", "&pdflatex", CLEAR_HELD_PAGE .. "\\input", "mylatexformat.ltx",
      self.dir .. "/" .. self.name,
    }, self:sysopts())
    kind = "mylatexformat"
  end

  local deps = {}
  for path in (read(self.dir .. "/latexpreview.fls") or ""):gmatch("INPUT ([^\n]+)") do
    local src = self:to_source(path)
    if src ~= self.main and self:contains(src) then deps[path] = stamp(self:to_build(src)) end
  end
  self.fmt_seq = self.fmt_seq + 1
  self.fmt = {
    hash = hash,
    seq = self.fmt_seq,
    ok = r.code == 0,
    deps = deps,
    kind = kind,
    begin_line = parsed.begin_line,
    overlay_seq = self.overlay_seq,
    path = self.dir .. "/latexpreview",
  }
  self:save_disk_cache()
  return self.fmt.ok and self.fmt or nil
end

function C:aux_files(dir)
  dir = dir or self.dir
  local files = {}
  for name in vim.fs.dir(dir, { depth = 4, skip = function(d) return not d:match("^w%d+$") and d ~= "fontmap" and d ~= "body" end }) do
    if vim.tbl_contains(AUX, name:match("%.(%w+)$")) then files[name] = read(dir .. "/" .. name) end
  end
  return files
end

function C:restore_good_aux()
  for name in pairs(self:aux_files()) do
    if not self.good[name] then os.remove(self.dir .. "/" .. name) end
  end
  for name, data in pairs(self.good) do write(self.dir .. "/" .. name, data) end
end

function C:bib_key_and_tool(aux)
  local main_aux = aux[self.job .. ".aux"] or ""
  local bcf = aux[self.job .. ".bcf"]
  local key, tool
  if bcf then
    key, tool = bcf, "biber"
  elseif main_aux:find("\\bibdata", 1, true) then
    local parts = {}
    for name, text in vim.spairs(aux) do
      if name:match("%.aux$") then
        for l in text:gmatch("\\citation{[^\n]*") do parts[#parts + 1] = l end
        for l in text:gmatch("\\bib%a+{[^\n]*") do
          if not l:match("^\\bibcite") then parts[#parts + 1] = l end
        end
      end
    end
    key, tool = table.concat(parts, "\n"), "bibtex"
  else
    return nil, nil
  end
  for name in vim.fs.dir(self.root, { depth = 3 }) do
    if name:match("%.bib$") then key = key .. name .. stamp(self:to_build(self.root .. "/" .. name)) end
  end
  return key, tool
end

function C:bibliography(aux)
  local key, tool = self:bib_key_and_tool(aux)
  if not key or key == self.bibkey then return false end
  self.bibkey = key
  local cmd = tool == "biber"
    and { "biber", "--input-directory=" .. self.dir, "--output-directory=" .. self.dir, self.job }
    or { "bibtex", self.dir .. "/" .. self.job }
  self:run_tracked(cmd, self:sysopts(true))
  return true
end

function C:bibliography_needed(aux)
  local key = self:bib_key_and_tool(aux)
  return key ~= nil and key ~= self.bibkey
end

local function parse_errors(self, log)
  local out = {}
  for line in log:gmatch("[^\r\n]+") do
    local file, lnum, msg = line:match("^(.-):(%d+): (.+)$")
    if file and file:match("%.%w+$") and not msg:match("^%s*==>") then
      out[#out + 1] = { file = self:to_source(file), line = tonumber(lnum), message = msg }
    end
  end
  if #out == 0 then
    local msg = log:match("\n! ([^\r\n]+)") or "LaTeX failed; see " .. self:path("log")
    out[1] = { file = self.main, line = 1, message = msg }
  end
  return out
end

local function ckpt_key(split_line, sub_file, sub_split)
  if sub_file and sub_split and sub_split > 1 then
    return ("%d:%s:%d"):format(split_line, sub_file, sub_split)
  end
  return tostring(split_line)
end

-- Compute a hash covering all prefix lines up to split_line - 1 (plus optional
-- sub-file prefix lines up to sub_split - 1) and any files included within them.
function C:prefix_info(body_lines, body_start, split_line, sub_file, sub_split)
  if split_line <= body_start and (not sub_file or (sub_split or 1) <= 1) then
    return "", nil, "empty"
  end

  local main_parts = {}
  for i = body_start, split_line - 1 do
    main_parts[#main_parts + 1] = body_lines[i]
  end
  local prefix_text = #main_parts > 0 and (table.concat(main_parts, "\n") .. "\n") or ""

  local sub_prefix_text = nil
  local sub_lines = nil
  if sub_file and sub_split and sub_split > 1 then
    local txt = read(self:to_build(sub_file))
    if txt then
      sub_lines = Fast.split_lines(txt)
      local sp = {}
      for i = 1, math.min(sub_split - 1, #sub_lines) do sp[#sp + 1] = sub_lines[i] end
      sub_prefix_text = #sp > 0 and (table.concat(sp, "\n") .. "\n") or ""
    end
  end

  local hash_parts = { prefix_text, sub_prefix_text or "" }
  local seen = {}
  local function scan(lines_arr, from_l, to_l, depth)
    if depth > 3 or not lines_arr or from_l > to_l then return end
    local incs = Fast.collect_includes(lines_arr, from_l, to_l, self.root)
    for _, src in ipairs(incs) do
      if not seen[src] then
        seen[src] = true
        local bp = self:to_build(src)
        hash_parts[#hash_parts + 1] = src .. ":" .. stamp(bp)
        local txt = read(bp)
        if txt then
          local sub = Fast.split_lines(txt)
          scan(sub, 1, #sub, depth + 1)
        end
      end
    end
  end
  scan(body_lines, body_start, split_line - 1, 1)
  if sub_lines and sub_split and sub_split > 1 then
    scan(sub_lines, 1, math.min(sub_split - 1, #sub_lines), 1)
  end
  return prefix_text, sub_prefix_text, vim.fn.sha256(table.concat(hash_parts, "\0"))
end

-- Compute a preamble signature for LuaLaTeX (no .fmt file, so track preamble text
-- + any project-local preamble includes / .sty / .cls files).
function C:preamble_sig(preamble)
  if not preamble then return nil end
  local parts = { preamble }
  local pre_lines = Fast.split_lines(preamble)
  local incs = Fast.collect_includes(pre_lines, 1, #pre_lines, self.root)
  for _, src in ipairs(incs) do
    parts[#parts + 1] = src .. ":" .. stamp(self:to_build(src))
  end
  for name in vim.fs.dir(self.root, { depth = 2, skip = function(d) return not d:match("^%.") end }) do
    if name:match("%.sty$") or name:match("%.cls$") then
      local p = self.root .. "/" .. name
      parts[#parts + 1] = name .. ":" .. stamp(self:to_build(p))
    end
  end
  return vim.fn.sha256(table.concat(parts, "\0"))
end

function C:warm_key(parsed)
  if self.engine == "pdflatex" then
    return (self.fmt and self.fmt.ok and self.fmt.kind == "raw") and ("pdf:" .. self.fmt.seq) or nil
  elseif self.engine == "lualatex" then
    local sig = parsed and self:preamble_sig(parsed.preamble)
    return sig and ("lua:" .. sig) or nil
  end
  return nil
end

function C:can_use_fast()
  if self.stopped or self.warm_disabled or not self.base then return false end
  if self.engine == "pdflatex" then
    return self.fmt ~= nil and self.fmt.ok and self.fmt.kind == "raw"
  elseif self.engine == "lualatex" then
    return self.base.engine == "lualatex"
  end
  return false
end

function C:kill_pool()
  for _, w in ipairs(self.pool) do
    w:kill()
    Fast.remove_dir(w.wdir)
  end
  self.pool = {}
end

function C:retire_old_versions(v)
  for _, ext in ipairs({ ".pdf", ".synctex", ".synctex.gz" }) do
    os.remove(self.dir .. "/view-" .. (v - 2) .. ext)
  end
  local old_wdir = self.version_wdirs[v - 2]
  if old_wdir then
    self.version_wdirs[v - 2] = nil
    -- Only remove if not still referenced by self.base
    if not (self.base and self.base.wdir == old_wdir) then
      Fast.remove_dir(old_wdir)
    end
  end
end

function C:save_disk_cache()
  Fast.save_cache(self.dir, {
    fmt = self.fmt and self.fmt.ok and {
      hash = self.fmt.hash,
      kind = self.fmt.kind,
      deps = self.fmt.deps,
      begin_line = self.fmt.begin_line,
    } or nil,
    fonts = self.fonts,
    pfb_paths = self.pfb_paths,
    tex_dirs = self.tex_dirs,
    tikz_boxes = self.tikz_boxes,
  })
end

function C:update_fast_map(log_text, fls_text)
  local changed = false
  local ext_pdf_changed = false
  if fls_text then
    local found_ext_pdf = false
    for path in fls_text:gmatch("INPUT ([^\r\n]+%.pdf)") do
      if path:sub(1, #self.dir) ~= self.dir then found_ext_pdf = true; break end
    end
    if found_ext_pdf ~= (self.has_ext_pdf == true) then
      self.has_ext_pdf = found_ext_pdf
      ext_pdf_changed = true
    end
  end
  if not self.no_fast_map then
    local _, added_f = Fast.extract_fonts(log_text, self.fonts)
    local _, added_p = Fast.extract_pfb_paths(log_text, self.pfb_paths)
    if added_f or added_p or ext_pdf_changed or not self.fast_map_dir
      or (next(self.pfb_paths) and not self.noemb_map_dir and not self.no_noemb) then
      Fast.ensure_stock_map(run)
      local mdir, ndir, fconf, fconf_hash = Fast.write_fast_map(self.dir, self.fonts, self.pfb_paths, self.has_ext_pdf)
      if mdir then self.fast_map_dir = mdir end
      if ndir and not self.no_noemb then
        local had_noemb = (self.noemb_map_dir ~= nil)
        self.noemb_map_dir = ndir
        if not had_noemb then self:kill_pool() end
      end
      if fconf then
        self.fonts_conf = fconf
        local sig = fconf_hash or stamp(fconf)
        if sig ~= self.fonts_conf_sig then
          self.fonts_conf_sig = sig
          if self.cb.fontconfig then self.cb.fontconfig(fconf, sig) end
        end
      end
      changed = true
    end
  end
  if fls_text and not self.no_fast_dbs then
    local _, added_d = Fast.extract_tex_dirs(fls_text, self.dir, self.root, self.pfb_paths, self.tex_dirs)
    if added_d or (next(self.tex_dirs) and not self.empty_dbs_dir) then
      self._tex_dirs_str = nil
      self.empty_dbs_dir = Fast.ensure_empty_dbs(self.dir)
      changed = true
    end
  end
  if changed then self:save_disk_cache() end
end

function C:get_parsed(text)
  if self.parsed_cache and self.parsed_cache.text == text then
    return self.parsed_cache
  end
  local preamble, body_lines, body_start, begin_line, raw_lines = Fast.split_preamble_body(text)
  local safe = body_lines and Fast.find_safe_splits(body_lines, body_start) or nil
  self.parsed_cache = {
    text = text,
    preamble = preamble,
    body_lines = body_lines,
    body_start = body_start,
    begin_line = begin_line,
    raw_lines = raw_lines,
    safe = safe,
  }
  return self.parsed_cache
end

function C:compute_checkpoint(text, hint_file, hint_line)
  local parsed = self:get_parsed(text)
  local body_lines, body_start, safe = parsed.body_lines, parsed.body_start, parsed.safe
  if not body_lines then return nil end
  local anchor = { split_line = body_start, sub_file = nil, sub_split = 1, key = ckpt_key(body_start) }
  if not self.base or #self.base.pages <= SHORT_DOC_PAGES then
    return anchor, body_lines, body_start, safe, parsed
  end

  local f = hint_file or self.cursor_file or self.edit_file or self.main
  local l = hint_line or self.cursor_line or self.edit_line or body_start
  local target_page = self.base.synctex_map and self.base.synctex_map:page_for(f, l) or 1

  if f ~= self.main then
    local inc_line, solo_input = Fast.find_include_line(body_lines, body_start, self.root, f)
    if not inc_line then
      return anchor, body_lines, body_start, safe, parsed
    end
    -- Try deep splitting INSIDE large standalone \input files!
    if solo_input and safe[inc_line] then
      local inc_txt = read(self:to_build(f))
      if inc_txt then
        local inc_lines = Fast.split_lines(inc_txt)
        if #inc_lines >= 30 then
          local inc_safe = Fast.find_safe_splits(inc_lines, 1)
          local sub_split = Fast.choose_file_checkpoint(1, inc_safe, self.base.synctex_map, f, l, target_page)
          while sub_split > 1 and self.bad_splits[ckpt_key(inc_line, f, sub_split)] do
            local prev = 1
            for k = sub_split - 1, 1, -1 do
              if inc_safe[k] and not self.bad_splits[ckpt_key(inc_line, f, k)] then prev = k; break end
            end
            sub_split = prev
          end
          if sub_split > 1 then
            local ck = { split_line = inc_line, sub_file = f, sub_split = sub_split, key = ckpt_key(inc_line, f, sub_split) }
            return ck, body_lines, body_start, safe, parsed
          end
        end
      end
    end
    local ckpt_line = Fast.choose_checkpoint(body_start, safe, self.base.synctex_map, inc_line, target_page)
    while ckpt_line > body_start and self.bad_splits[ckpt_key(ckpt_line)] do
      local prev = body_start
      for k = ckpt_line - 1, body_start, -1 do
        if safe[k] and not self.bad_splits[ckpt_key(k)] then prev = k; break end
      end
      ckpt_line = prev
    end
    return { split_line = ckpt_line, sub_file = nil, sub_split = 1, key = ckpt_key(ckpt_line) }, body_lines, body_start, safe, parsed
  end

  local ckpt_line = Fast.choose_checkpoint(body_start, safe, self.base.synctex_map, l, target_page)
  while ckpt_line > body_start and self.bad_splits[ckpt_key(ckpt_line)] do
    local prev = body_start
    for k = ckpt_line - 1, body_start, -1 do
      if safe[k] and not self.bad_splits[ckpt_key(k)] then prev = k; break end
    end
    ckpt_line = prev
  end
  return { split_line = ckpt_line, sub_file = nil, sub_split = 1, key = ckpt_key(ckpt_line) }, body_lines, body_start, safe, parsed
end

function C:spawn_pool_worker(parsed, body_lines, body_start, ckpt, nofiles)
  local wkey = self:warm_key(parsed)
  if not wkey then return nil end
  self.worker_seq = self.worker_seq + 1
  local id = self.worker_seq
  local wdir = self.dir .. "/w" .. id
  local prefix_text, sub_prefix_text, prefix_hash =
    self:prefix_info(body_lines, body_start, ckpt.split_line, ckpt.sub_file, ckpt.sub_split)
  local is_lua = (self.engine == "lualatex")
  local use_noemb = (not is_lua and self.noemb_map_dir ~= nil and not self.no_noemb)
  local use_fast_dbs = (not is_lua and self.empty_dbs_dir ~= nil and next(self.tex_dirs) ~= nil and not self.no_fast_dbs)
  local fast_end = nofiles

  -- Substitute prefix tikzpictures with exact-sized invisible boxes during warmup!
  local warm_prefix = prefix_text
  if not is_lua and warm_prefix ~= "" and next(self.tikz_boxes) then
    warm_prefix = Fast.replace_prefix_tikz(warm_prefix, self.tikz_boxes)
  end

  local w
  w = Fast.spawn_worker({
    id = id,
    engine = self.engine,
    wdir = wdir,
    src_dir = self.dir,
    subdirs = self.subdirs,
    root = self.root,
    job = self.job,
    fmt_path = not is_lua and self.fmt and self.fmt.path or nil,
    fmt_arg = (not is_lua and use_fast_dbs) and "latexpreview" or nil,
    preamble_text = is_lua and parsed.preamble or nil,
    fmt_hash = wkey,
    aux_hash = self.base.aux_hash,
    split_line = ckpt.split_line,
    sub_file = ckpt.sub_file,
    sub_split = ckpt.sub_split,
    ckpt_key = ckpt.key,
    prefix_text = warm_prefix,
    sub_prefix_text = sub_prefix_text,
    prefix_hash = prefix_hash,
    overlay_seq = self.overlay_seq,
    nofiles = nofiles,
    noemb = use_noemb,
    fast_end = fast_end,
    fast_dbs = use_fast_dbs,
    shell_escape = self.opts.shell_escape,
    env = self:env_overrides(false, is_lua and false or (use_noemb and "noemb" or "fast"), use_fast_dbs),
    timeout = self.opts.timeout,
    on_state_change = function(worker, prev_state)
      if self.stopped then return end
      if worker.state == "dead" and prev_state == "warming" and not worker.killed then
        for i, item in ipairs(self.pool) do
          if item == worker then table.remove(self.pool, i); break end
        end
        Fast.remove_dir(worker.wdir)
        if not is_lua and Fast.has_font_map_miss(worker.warm_buf) then
          if worker.noemb and not self.no_noemb then
            self.no_noemb = true
            self:kill_pool()
          elseif not self.no_fast_map then
            self.no_fast_map = true
            self.fast_map_dir = nil
            self:kill_pool()
          end
        elseif not is_lua and worker.fast_dbs and Fast.has_missing_file_err(worker.warm_buf) and not self.no_fast_dbs then
          self.no_fast_dbs = true
          self:kill_pool()
        elseif worker.split_line == body_start and not worker.sub_file then
          self.warm_disabled = true
          self:kill_pool()
          return
        else
          self.bad_splits[worker.ckpt_key or ckpt_key(worker.split_line, worker.sub_file, worker.sub_split)] = true
        end
      end
      if worker.state == "ready" or worker.state == "dead" then
        self:ensure_pool()
      end
    end,
  })
  if w.state ~= "dead" then
    w.fast_dbs = use_fast_dbs
    self.pool[#self.pool + 1] = w
  else
    Fast.remove_dir(wdir)
  end
  return w
end

function C:ensure_pool(text, hint_file, hint_line)
  if not self:can_use_fast() then return end
  text = text or self.last_text or read(self.dir .. "/" .. self.name)
  if not text then return end

  local ckpt, body_lines, body_start, _, parsed = self:compute_checkpoint(text, hint_file, hint_line)
  if not ckpt then return end
  local wkey = self:warm_key(parsed)
  if not wkey then return end

  local anchor_key = ckpt_key(body_start)
  local anchor_ckpt = { split_line = body_start, sub_file = nil, sub_split = 1, key = anchor_key }

  -- Multi-checkpoint retention: remember previous distinct non-anchor checkpoint
  -- so jumping back and forth between two sections stays instant!
  if self.target_ckpt and self.target_ckpt.key ~= ckpt.key and self.target_ckpt.key ~= anchor_key then
    self.prev_ckpt = self.target_ckpt
  end
  self.target_ckpt = ckpt
  if self.prev_ckpt and (self.prev_ckpt.key == ckpt.key or self.prev_ckpt.key == anchor_key) then
    self.prev_ckpt = nil
  end

  local is_short = (#self.base.pages <= SHORT_DOC_PAGES)
  local is_lua = (self.engine == "lualatex")
  local aux_hash = self.base.aux_hash

  local want_short = is_lua and 2 or 4
  local want_ckpt = is_lua and 2 or 4
  local max_warm_short = is_lua and 2 or 3
  local max_warm_long = is_lua and 2 or 4
  local want_anchor = is_short and want_short or (ckpt.key == anchor_key and want_ckpt or 1)

  local _, _, ckpt_phash = self:prefix_info(body_lines, body_start, ckpt.split_line, ckpt.sub_file, ckpt.sub_split)
  local prev_phash = nil
  if not is_short and self.prev_ckpt then
    local _, _, ph = self:prefix_info(body_lines, body_start, self.prev_ckpt.split_line, self.prev_ckpt.sub_file, self.prev_ckpt.sub_split)
    prev_phash = ph
  end

  -- Prune dead, stale, or excess workers (retaining 1 worker at prev_ckpt!).
  local alive = {}
  local warming_count = 0
  local anchor_count = 0
  local ckpt_count = 0
  local prev_count = 0

  local want_noemb = (not is_lua and self.noemb_map_dir ~= nil and not self.no_noemb)

  for _, w in ipairs(self.pool) do
    local is_anchor = (w.ckpt_key == anchor_key and (not is_short or not w.nofiles))
    local is_ckpt = (not is_short and ckpt.key ~= anchor_key and w.ckpt_key == ckpt.key and w.prefix_hash == ckpt_phash)
    local is_prev = (not is_short and self.prev_ckpt ~= nil and w.state == "ready"
      and w.ckpt_key == self.prev_ckpt.key and w.prefix_hash == prev_phash)
    local valid = (w.state == "warming" or w.state == "ready")
      and w.engine == self.engine
      and w.fmt_hash == wkey
      and w.aux_hash == aux_hash
      and (not want_noemb or w.noemb)
      and (is_anchor or is_ckpt or is_prev)
    if valid and is_anchor and anchor_count >= want_anchor then valid = false end
    if valid and is_ckpt and ckpt_count >= want_ckpt then valid = false end
    if valid and is_prev and prev_count >= 1 then valid = false end
    if valid then
      alive[#alive + 1] = w
      if w.state == "warming" then warming_count = warming_count + 1 end
      if is_anchor then anchor_count = anchor_count + 1 end
      if is_ckpt then ckpt_count = ckpt_count + 1 end
      if is_prev then prev_count = prev_count + 1 end
    else
      w:kill()
      Fast.remove_dir(w.wdir)
    end
  end
  self.pool = alive

  if is_short then
    while anchor_count < want_short and warming_count < max_warm_short do
      self:spawn_pool_worker(parsed, body_lines, body_start, anchor_ckpt, false)
      anchor_count = anchor_count + 1
      warming_count = warming_count + 1
    end
  else
    if ckpt.key == anchor_key then
      while anchor_count < want_ckpt and warming_count < max_warm_long do
        self:spawn_pool_worker(parsed, body_lines, body_start, anchor_ckpt, true)
        anchor_count = anchor_count + 1
        warming_count = warming_count + 1
      end
    else
      while ckpt_count < want_ckpt and warming_count < max_warm_long do
        self:spawn_pool_worker(parsed, body_lines, body_start, ckpt, true)
        ckpt_count = ckpt_count + 1
        warming_count = warming_count + 1
      end
      if anchor_count < 1 and warming_count < max_warm_long then
        self:spawn_pool_worker(parsed, body_lines, body_start, anchor_ckpt, true)
        anchor_count = anchor_count + 1
        warming_count = warming_count + 1
      end
    end
  end

  self:reset_idle_timer()
end

function C:schedule_pool(text, hint_file, hint_line, delay_ms)
  if self.stopped or not self.pool_timer or self.pool_timer:is_closing() then return end
  self.pool_timer:start(delay_ms or 25, 0, vim.schedule_wrap(function()
    if not self.stopped then
      self:ensure_pool(text, hint_file, hint_line)
    end
  end))
end

function C:reset_idle_timer()
  if self.stopped or not self.idle_timer or self.idle_timer:is_closing() then return end
  self.idle_timer:start(IDLE_TRIM_MS, 0, vim.schedule_wrap(function()
    if self.stopped then return end
    -- Keep at most 1 ready worker per checkpoint key when idle to save RAM.
    local kept_key, keep = {}, {}
    for _, w in ipairs(self.pool) do
      local k = w.ckpt_key or tostring(w.split_line)
      if w.state == "ready" and not kept_key[k] then
        kept_key[k] = true
        keep[#keep + 1] = w
      else
        w:kill()
        Fast.remove_dir(w.wdir)
      end
    end
    self.pool = keep
  end))
end

local function worker_better(a, b)
  if not b then return true end
  if a.split_line ~= b.split_line then return a.split_line > b.split_line end
  return (a.sub_split or 1) > (b.sub_split or 1)
end

-- Pick the best valid warm worker for an edit at (edit_file, edit_line, edit_main_line, target_page).
function C:pick_worker(parsed, body_lines, body_start, edit_file, edit_line, edit_main_line, target_page, diff_line)
  local wkey = self:warm_key(parsed)
  if not wkey then return nil end
  local aux_hash = self.base.aux_hash
  local is_short = (#self.base.pages <= SHORT_DOC_PAGES)
  local want_noemb = (self.engine == "pdflatex" and self.noemb_map_dir ~= nil and not self.no_noemb)
  local phash_cache = {}
  local function prefix_matches(w)
    -- Zero-cost fast check: if nothing before w.split_line changed in main.tex
    -- and no overlay files changed since w was warmed, prefix is guaranteed identical!
    if w.overlay_seq == self.overlay_seq and (not diff_line or diff_line >= w.split_line) then
      if not w.sub_file then return true end
      if edit_file == w.sub_file and (edit_line or 1) >= (w.sub_split or 1) then return true end
    end
    local k = w.ckpt_key or ckpt_key(w.split_line, w.sub_file, w.sub_split)
    if not phash_cache[k] then
      local _, _, h = self:prefix_info(body_lines, body_start, w.split_line, w.sub_file, w.sub_split)
      phash_cache[k] = h
    end
    return w.prefix_hash == phash_cache[k]
  end

  local best_ready, best_ready_idx
  local best_warm_ckpt, best_warm_ckpt_idx
  local best_warm_anchor, best_warm_anchor_idx

  for i, w in ipairs(self.pool) do
    local pos_ok
    if w.sub_file then
      pos_ok = (edit_file == w.sub_file and (edit_line or 1) >= (w.sub_split or 1) and edit_main_line >= w.split_line)
    else
      pos_ok = (w.split_line <= edit_main_line)
    end
    local ok = pos_ok
      and (w.state == "ready" or w.state == "warming")
      and w.engine == self.engine
      and w.fmt_hash == wkey
      and w.aux_hash == aux_hash
      and (not is_short or want_noemb or not w.nofiles)
      and prefix_matches(w)
    if ok then
      local is_anchor = (w.split_line == body_start and not w.sub_file)
      if w.state == "ready" then
        if worker_better(w, best_ready) then
          best_ready, best_ready_idx = w, i
        end
      elseif not is_anchor then
        if worker_better(w, best_warm_ckpt)
          or (best_warm_ckpt and w.ckpt_key == best_warm_ckpt.ckpt_key and w.started_at < best_warm_ckpt.started_at) then
          best_warm_ckpt, best_warm_ckpt_idx = w, i
        end
      else
        if not best_warm_anchor or w.started_at < best_warm_anchor.started_at then
          best_warm_anchor, best_warm_anchor_idx = w, i
        end
      end
    end
  end

  if best_ready and best_warm_ckpt and worker_better(best_warm_ckpt, best_ready) and target_page > 12 then
    local elapsed_ms = (uv.hrtime() - best_warm_ckpt.started_at) / 1e6
    if elapsed_ms >= 80 then
      table.remove(self.pool, best_warm_ckpt_idx)
      return best_warm_ckpt
    end
  end
  if best_ready then
    table.remove(self.pool, best_ready_idx)
    return best_ready
  end
  if best_warm_ckpt then
    table.remove(self.pool, best_warm_ckpt_idx)
    return best_warm_ckpt
  end
  if best_warm_anchor then
    table.remove(self.pool, best_warm_anchor_idx)
    return best_warm_anchor
  end
  return nil
end

function C:read_pages_from_pdf(pdf)
  local info = self:run_tracked({ "pdfinfo", "-f", "1", "-l", "99999", pdf }, { text = true })
  local pages = {}
  for w, h in (info.stdout or ""):gmatch("Page%s+%d+ size:%s+([%d.]+) x ([%d.]+)") do
    pages[#pages + 1] = { tonumber(w), tonumber(h) }
  end
  return pages
end

function C:publish_full(src_pdf, src_synctex, pages, ms, main_build_path, copy_from_main, wdir, edit_page, is_settle)
  local v = self.version + 1
  local pdf, synctex_dst
  if copy_from_main then
    pdf = self.dir .. "/view-" .. v .. ".pdf"
    if not uv.fs_copyfile(src_pdf, pdf) then return nil end
    if src_synctex and uv.fs_stat(src_synctex) then
      local ext = src_synctex:match("%.synctex%.gz$") and ".synctex.gz" or ".synctex"
      synctex_dst = self.dir .. "/view-" .. v .. ext
      uv.fs_copyfile(src_synctex, synctex_dst)
    end
  else
    -- Worker PDF lives in its isolated wdir; zero-copy reference!
    pdf = src_pdf
    synctex_dst = src_synctex
    self.version_wdirs[v] = wdir
  end

  if not pages or #pages == 0 then
    pages = self:read_pages_from_pdf(pdf)
  end
  if #pages == 0 then return nil end

  self.version = v
  self:retire_old_versions(v)
  local ready = {
    version = v,
    pages = pages,
    ms = ms,
    pdf = pdf,
    synctex = synctex_dst,
    main_build_path = main_build_path,
    edit_page = edit_page,
    wdir = wdir,
    settle = is_settle or nil,
  }
  self.cb.ready(ready)
  return ready
end

function C:publish_partial(patch_pdf, patch_synctex, lp_pages, keep_from, stop_page, ms, suffix_path, wdir, edit_page, sub_build_map)
  local v = self.version + 1
  local base = self.base
  local keep_to = lp_pages[#lp_pages].page

  local pages = {}
  for i, dims in ipairs(base.pages) do pages[i] = dims end
  for _, lp in ipairs(lp_pages) do
    pages[lp.page] = { lp.w, lp.h }
  end
  if stop_page >= 999999 then
    -- Ran to \end{document}: exact final page count is keep_to.
    while #pages > keep_to do pages[#pages] = nil end
  end

  local page_sources = {}
  for i = 1, #pages do
    page_sources[i] = {
      pdf = base.pdf,
      page = math.min(i, #base.pages),
      synctex_offset = 0,
      main_build_path = base.main_build_path,
    }
  end
  for idx, lp in ipairs(lp_pages) do
    page_sources[lp.page] = {
      pdf = patch_pdf,
      page = idx,
      synctex_offset = keep_from - 1,
      main_build_path = suffix_path,
      sub_build_map = sub_build_map,
    }
  end

  self.version = v
  self.version_wdirs[v] = wdir
  self:retire_old_versions(v)
  local ready = {
    version = v,
    pages = pages,
    ms = ms,
    pdf = base.pdf,
    main_build_path = base.main_build_path,
    page_sources = page_sources,
    patch = {
      pdf = patch_pdf,
      synctex = patch_synctex,
      from = keep_from,
      to = keep_to,
      synctex_offset = keep_from - 1,
      main_build_path = suffix_path,
      sub_build_map = sub_build_map,
    },
    edit_page = math.max(1, math.min(edit_page or keep_from, #pages)),
    partial = true,
  }
  self.cb.ready(ready)
  return ready
end

-- Try compiling on a pre-warmed pdflatex/lualatex worker.
-- Returns true if handled (published or reported real user error), false to fall back.
function C:compile_fast(text, t0, parsed, diff_line_in)
  if not self:can_use_fast() then return false end
  parsed = parsed or self:get_parsed(text)
  local body_lines, body_start, raw_lines = parsed.body_lines, parsed.body_start, parsed.raw_lines
  if not body_lines then return false end

  local edit_file = self.edit_file or self.main
  local edit_line = self.edit_line
  local diff_line = diff_line_in
  if diff_line == nil then
    diff_line = Fast.diff_first_line(self.base.main_lines, raw_lines)
  end

  -- Detect if main.tex changed (handles automated edits / undo / :s/// without cursor move).
  local edit_main_line
  if diff_line then
    edit_main_line = diff_line
    if edit_file == self.main or not edit_line then
      edit_file = self.main
      edit_line = diff_line
    else
      local inc_line = Fast.find_include_line(body_lines, body_start, self.root, edit_file)
      if inc_line and inc_line < edit_main_line then
        edit_main_line = inc_line
      else
        edit_file = self.main
        edit_line = diff_line
      end
    end
  else
    edit_main_line = edit_file == self.main and (edit_line or body_start)
      or (Fast.find_include_line(body_lines, body_start, self.root, edit_file) or body_start)
  end

  -- Also check if an included file changed earlier than edit_line (handles edits without cursor move).
  if edit_file ~= self.main then
    local prev_sub = self.base.sub_lines and self.base.sub_lines[edit_file]
    local cur_sub_txt = read(self:to_build(edit_file))
    if prev_sub and cur_sub_txt then
      local sub_diff = Fast.diff_first_line(prev_sub, Fast.split_lines(cur_sub_txt))
      if sub_diff and (not edit_line or sub_diff < edit_line) then
        edit_line = sub_diff
      end
    end
  end

  local target_page = 1
  if self.base.synctex_map then
    target_page = self.base.synctex_map:page_for(edit_file, edit_line or edit_main_line) or 1
  end

  local w = self:pick_worker(parsed, body_lines, body_start, edit_file, edit_line, edit_main_line, target_page, diff_line)
  if not w then
    self:ensure_pool(text, edit_file, edit_line or edit_main_line)
    return false
  end

  if w.state == "warming" then
    self.active_worker = w
    local co = coroutine.running()
    w:wait_ready(function(ok)
      local good, e = coroutine.resume(co, ok)
      if not good then vim.notify("latex-preview: " .. tostring(e), vim.log.levels.ERROR) end
    end)
    local ready_ok = coroutine.yield()
    self.active_worker = nil
    if self.stopped or not ready_ok then
      Fast.remove_dir(w.wdir)
      return self.stopped
    end
  end

  -- Write exact-line-numbered suffix file(s) for the worker.
  local suffix_path = w.wdir .. "/body/" .. self.name
  local sub_build_map = nil
  local suff_parts = {}
  if w.sub_file and w.sub_split and w.sub_split > 1 then
    local sub_rel = w.sub_file:sub(#self.root + 2)
    local sub_txt = read(self:to_build(w.sub_file)) or ""
    local sub_lines = Fast.split_lines(sub_txt)
    local sub_parts = {}
    for i = 1, w.sub_split - 1 do sub_parts[i] = "%" end
    for i = w.sub_split, #sub_lines do sub_parts[i] = sub_lines[i] end
    local sub_suffix_path = w.wdir .. "/inc_body/" .. sub_rel
    write(sub_suffix_path, table.concat(sub_parts, "\n") .. "\n")
    sub_build_map = { [w.sub_file] = sub_suffix_path }

    for i = 1, w.split_line - 1 do suff_parts[i] = "%" end
    suff_parts[w.split_line] = Fast.tex_input_cmd(sub_suffix_path)
    for i = w.split_line + 1, #body_lines do suff_parts[i] = body_lines[i] end
  else
    for i = 1, w.split_line - 1 do suff_parts[i] = "%" end
    for i = w.split_line, #body_lines do suff_parts[i] = body_lines[i] end
  end
  write(suffix_path, table.concat(suff_parts, "\n") .. "\n")

  local total_pages = #self.base.pages
  local is_short = (total_pages <= SHORT_DOC_PAGES)
  local keep_from, stop_page
  if is_short and w.split_line == body_start and not w.sub_file then
    keep_from, stop_page = 1, 999999
  else
    if w.split_line > body_start or w.sub_file then
      keep_from = w.shipped_in_prefix + 1
    else
      keep_from = math.max(1, target_page)
    end
    if target_page >= total_pages - 1 then
      stop_page = 999999
    elseif keep_from < target_page then
      stop_page = target_page
    else
      stop_page = math.min(total_pages, math.max(keep_from, target_page + 1))
    end
  end

  self.active_worker = w
  local co = coroutine.running()
  w:run_suffix(suffix_path, keep_from, stop_page, self.opts.timeout, function(r)
    local good, e = coroutine.resume(co, r)
    if not good then vim.notify("latex-preview: " .. tostring(e), vim.log.levels.ERROR) end
  end)
  local r = coroutine.yield()
  self.active_worker = nil

  if self.stopped then
    Fast.remove_dir(w.wdir)
    return true
  end
  if r.killed then
    Fast.remove_dir(w.wdir)
    return false
  end

  -- Check for missing font in noemb/fast.map (pdflatex only); fall back cleanly.
  if self.engine == "pdflatex" and (Fast.has_font_map_miss(r.stdout) or Fast.has_font_map_miss(r.warm_stdout)) then
    if w.noemb and not self.no_noemb then
      self.no_noemb = true
      self:kill_pool()
      Fast.remove_dir(w.wdir)
      return false
    elseif not self.no_fast_map then
      self.no_fast_map = true
      self.fast_map_dir = nil
      self:kill_pool()
      Fast.remove_dir(w.wdir)
      return false
    end
  end

  -- Check for missing system file under filtered TEXMFDBS; fall back cleanly.
  if w.fast_dbs and not self.no_fast_dbs and ((r.code ~= 0 and Fast.has_missing_file_err(r.stdout))
    or Fast.has_undefined_shape(r.stdout) or Fast.has_undefined_shape(r.warm_stdout)) then
    self.no_fast_dbs = true
    self:kill_pool()
    Fast.remove_dir(w.wdir)
    return false
  end

  if r.code ~= 0 then
    local log = r.code == 124 and "\n! Compilation timed out\n" or ((r.stdout or "") .. "\n")
    local errs = parse_errors(self, log)
    Fast.remove_dir(w.wdir)
    local is_anchor = (w.split_line == body_start and not w.sub_file)
    local is_user_err = is_anchor
      or (errs[1] and (
        (w.sub_file and errs[1].file == w.sub_file and errs[1].line >= (w.sub_split or 1))
        or (not w.sub_file and errs[1].file ~= self.main)
        or (errs[1].file == self.main and errs[1].line >= w.split_line)
      ))
    if is_user_err then
      self.settle_needed = false
      self.cb.failed(errs)
      self:schedule_pool(text, edit_file, edit_line or edit_main_line, 25)
      return true
    end
    self.bad_splits[w.ckpt_key or ckpt_key(w.split_line, w.sub_file, w.sub_split)] = true
    return false
  end

  local lp_pages = Fast.parse_lp_pages(r.stdout)
  local patch_pdf = w.wdir .. "/" .. self.job .. ".pdf"
  local patch_synctex = w.wdir .. "/" .. self.job .. ".synctex"
  if #lp_pages == 0 or not uv.fs_stat(patch_pdf) then
    Fast.remove_dir(w.wdir)
    return false
  end

  local ms = math.floor((uv.hrtime() - t0) / 1e6)
  local full_run = (keep_from == 1 and stop_page >= 999999)

  if full_run and not w.nofiles then
    local pages = {}
    for _, lp in ipairs(lp_pages) do pages[#pages + 1] = { lp.w, lp.h } end
    local w_aux = self:aux_files(w.wdir)
    local aux_changed = not vim.deep_equal(w_aux, self.good)
    local bib_needed = self:bibliography_needed(w_aux)

    local prev_base_wdir = self.base.wdir
    local ready = self:publish_full(patch_pdf, patch_synctex, pages, ms, suffix_path, false, w.wdir, target_page)
    if not ready then
      Fast.remove_dir(w.wdir)
      return false
    end

    if not aux_changed and not bib_needed then
      local sub_lines = self.base.sub_lines
      if edit_file ~= self.main then
        local txt = read(self:to_build(edit_file))
        if txt then
          sub_lines = vim.tbl_extend("force", sub_lines or {}, { [edit_file] = Fast.split_lines(txt) })
        end
      end
      self.base = {
        engine = self.engine,
        pdf = ready.pdf,
        synctex = ready.synctex,
        pages = ready.pages,
        aux_hash = self.base.aux_hash,
        main_build_path = suffix_path,
        main_lines = raw_lines,
        sub_lines = sub_lines,
        synctex_map = Fast.parse_synctex(patch_synctex, function(p) return self:to_source(p) end,
          function(p) return self:contains(p) end, self.main) or self.base.synctex_map,
        wdir = w.wdir,
      }
      if prev_base_wdir and prev_base_wdir ~= w.wdir and not vim.tbl_contains(self.version_wdirs, prev_base_wdir) then
        Fast.remove_dir(prev_base_wdir)
      end
      self.settle_needed = false
      self:schedule_pool(text, edit_file, edit_line or edit_main_line, 25)
      return true
    end

    -- Auxiliary files or bibliography changed: commit w_aux and finish settling.
    for name in pairs(self:aux_files()) do
      if not w_aux[name] then os.remove(self.dir .. "/" .. name) end
    end
    for name, data in pairs(w_aux) do write(self.dir .. "/" .. name, data) end
    self.good = w_aux
    self:kill_pool()
    self:bibliography(w_aux)
    if not self.stopped and not self.dirty then
      self:compile_full(text, t0, true)
    end
    return true
  end

  -- Partial / checkpoint fast build: publish immediately, then settle after typing pauses.
  self:publish_partial(patch_pdf, patch_synctex, lp_pages, keep_from, stop_page, ms, suffix_path, w.wdir, target_page, sub_build_map)
  self.settle_needed = true
  self:schedule_pool(text, edit_file, edit_line or edit_main_line, 25)
  return true
end

function C:snapshot_sub_lines(body_lines, body_start)
  if not body_lines then return {} end
  local out = {}
  local incs = Fast.collect_includes(body_lines, body_start, #body_lines, self.root)
  for _, src in ipairs(incs) do
    local txt = read(self:to_build(src))
    if txt then out[src] = Fast.split_lines(txt) end
  end
  return out
end

-- Normal full build (handles first build, fallback, LuaLaTeX/XeLaTeX, and background settle).
function C:compile_full(text, t0, is_settle)
  local engine = engine_for(text, self.opts.engine)
  if engine ~= self.engine then
    self.engine = engine
    self:kill_pool()
    self.bad_splits = {}
  end
  local parsed = self:get_parsed(text)
  local fmt = self:format(text, engine, parsed)
  if self.stopped or (is_settle and self.settle_cancelled) then return end

  local body_lines, body_start, raw_lines = parsed.body_lines, parsed.body_start, parsed.raw_lines
  local use_raw = (fmt and fmt.ok and fmt.kind == "raw" and body_lines ~= nil)
  local body_path = self.dir .. "/body/" .. self.name
  if use_raw then
    write(body_path, table.concat(body_lines, "\n") .. "\n")
  end

  -- Keep first build on stock pdftex.map (unless cached) so we discover every font used.
  local map_mode = (engine == "pdflatex" and self.base ~= nil and self.fast_map_dir ~= nil and not self.no_fast_map) and "fast" or false
  local use_fast_dbs = (engine == "pdflatex" and use_raw and self.base ~= nil and self.empty_dbs_dir ~= nil
    and next(self.tex_dirs) ~= nil and not self.no_fast_dbs)
  local main_build_path = use_raw and body_path or (self.dir .. "/" .. self.name)
  local want_tikz_hook = (engine == "pdflatex" and use_raw and not self.no_tikz_hook and text:find("tikzpicture", 1, true) ~= nil)

  for _ = 1, 4 do
    local cmd = { engine, "-interaction=nonstopmode", "-halt-on-error", "-file-line-error", "-synctex=-1" }
    if self.opts.shell_escape then cmd[#cmd + 1] = "-shell-escape" end
    if engine == "pdflatex" and use_raw then
      -- Bare -fmt=latexpreview + TEXFORMATS lets Web2C -recorder write <job>.fls cleanly.
      cmd[#cmd + 1] = "-recorder"
      cmd[#cmd + 1] = "-fmt=latexpreview"
    elseif fmt then
      cmd[#cmd + 1] = "-fmt=" .. fmt.path
    end
    cmd[#cmd + 1] = "-output-directory=" .. self.dir
    cmd[#cmd + 1] = "-jobname=" .. self.job
    if use_raw then
      local hook = [[\AddToHook{shipout/before}{\typeout{LP_PAGE:0:\the\pdfpagewidth:\the\pdfpageheight}}]]
      if want_tikz_hook then
        hook = hook
          .. [[\newcount\lptikz\lptikz=0\relax\newbox\lptbox]]
          .. [[\AddToHook{env/tikzpicture/before}{\leavevmode\setbox\lptbox=\hbox\bgroup}]]
          .. [[\AddToHook{env/tikzpicture/after}{\egroup\global\advance\lptikz by 1\relax\typeout{LP_TIKZ:\the\lptikz:\number\wd\lptbox:\number\ht\lptbox:\number\dp\lptbox}\box\lptbox}]]
      end
      local comp = engine == "pdflatex" and [[\pdfcompresslevel=0\pdfobjcompresslevel=0]] or ""
      cmd[#cmd + 1] = hook .. comp .. [[\begin{document}]] .. Fast.tex_input_cmd(body_path)
    else
      cmd[#cmd + 1] = self.dir .. "/" .. self.name
    end

    local r = self:run_tracked(cmd, self:sysopts(false, map_mode, use_fast_dbs))
    if self.stopped then return end
    if is_settle and self.settle_cancelled then
      self:restore_good_aux()
      return
    end

    if use_fast_dbs and ((r.code ~= 0 and Fast.has_missing_file_err(r.stdout)) or Fast.has_undefined_shape(r.stdout)) then
      self.no_fast_dbs = true
      use_fast_dbs = false
      self:kill_pool()
      self:restore_good_aux()
      r = self:run_tracked(cmd, self:sysopts(false, map_mode, false))
      if self.stopped or (is_settle and self.settle_cancelled) then
        if is_settle and self.settle_cancelled then self:restore_good_aux() end
        return
      end
    end

    if map_mode and Fast.has_font_map_miss(r.stdout) then
      self.no_fast_map = true
      self.fast_map_dir = nil
      self:kill_pool()
      map_mode = false
      self:restore_good_aux()
      r = self:run_tracked(cmd, self:sysopts(false, false, use_fast_dbs))
      if self.stopped or (is_settle and self.settle_cancelled) then
        if is_settle and self.settle_cancelled then self:restore_good_aux() end
        return
      end
    end

    if r.code ~= 0 then
      if want_tikz_hook then
        want_tikz_hook = false
        self.no_tikz_hook = true
      end
      if use_raw and not self.base then
        use_raw = false
        main_build_path = self.dir .. "/" .. self.name
        self:restore_good_aux()
        local fcmd = { engine, "-interaction=nonstopmode", "-halt-on-error", "-file-line-error", "-synctex=-1" }
        if self.opts.shell_escape then fcmd[#fcmd + 1] = "-shell-escape" end
        fcmd[#fcmd + 1] = "-output-directory=" .. self.dir
        fcmd[#fcmd + 1] = "-jobname=" .. self.job
        fcmd[#fcmd + 1] = self.dir .. "/" .. self.name
        r = self:run_tracked(fcmd, self:sysopts(false, false))
        if self.stopped then return end
      end
    end

    if r.code ~= 0 then
      -- A halted run truncates the .aux files; put the last good ones back.
      self:restore_good_aux()
      local log = r.code == 127 and r.stderr or ((r.stdout or "") .. "\n")
      if r.code == 124 then log = "\n! Compilation timed out\n" end
      self.settle_needed = false
      self.cb.failed(parse_errors(self, log))
      return
    end

    local aux = self:aux_files()
    local changed = not vim.deep_equal(aux, self.good)
    self.good = aux

    local lp_pages = Fast.parse_lp_pages(r.stdout)
    local pages
    if #lp_pages > 0 then
      pages = {}
      for _, lp in ipairs(lp_pages) do pages[#pages + 1] = { lp.w, lp.h } end
    end

    local synctex_src = uv.fs_stat(self:path("synctex")) and self:path("synctex") or self:path("synctex.gz")
    local ready = self:publish_full(self:path("pdf"), synctex_src, pages, math.floor((uv.hrtime() - t0) / 1e6), main_build_path, true, nil, not self.base and 1 or nil, is_settle)
    if ready then
      local old_aux_hash = self.base and self.base.aux_hash
      local new_aux_hash = hash_aux(aux)
      local prev_base_wdir = self.base and self.base.wdir
      local st_map = (ready.synctex and ready.synctex:match("%.synctex$"))
        and Fast.parse_synctex(ready.synctex, function(p) return self:to_source(p) end,
          function(p) return self:contains(p) end, self.main)
        or nil
      self.base = {
        engine = engine,
        pdf = ready.pdf,
        synctex = ready.synctex,
        pages = ready.pages,
        aux_hash = new_aux_hash,
        main_build_path = main_build_path,
        main_lines = raw_lines or Fast.split_lines(text),
        sub_lines = self:snapshot_sub_lines(body_lines, body_start or 1),
        synctex_map = st_map,
      }
      if prev_base_wdir and not vim.tbl_contains(self.version_wdirs, prev_base_wdir) then
        Fast.remove_dir(prev_base_wdir)
      end
      if engine == "pdflatex" then
        if want_tikz_hook then
          local tboxes = Fast.parse_tikz_boxes(r.stdout)
          if next(tboxes) then self.tikz_boxes = tboxes end
        end
        -- The preamble's own .fls matters too: packages keep .fd files next to their .sty.
        self:update_fast_map(read(self:path("log")) or r.stdout,
          (read(self:path("fls")) or "") .. "\n" .. (use_raw and read(self.dir .. "/latexpreview.fls") or ""))
      end
      if old_aux_hash and old_aux_hash ~= new_aux_hash then
        self:kill_pool()
      end
    end

    local bib = self:bibliography(aux)
    if self.stopped or (is_settle and self.settle_cancelled) then return end
    if self.dirty or not (changed or bib) then
      if not self.dirty then
        self.settle_needed = false
        if (engine == "pdflatex" or engine == "lualatex") and self:can_use_fast() then
          self:ensure_pool(text)
        end
      end
      return
    end
  end
  self.settle_needed = false
  if (engine == "pdflatex" or engine == "lualatex") and self:can_use_fast() then
    self:ensure_pool(text)
  end
end

function C:compile_once()
  local text = self:sync_buffers()
  self.last_text = text
  local engine = engine_for(text, self.opts.engine)
  if engine ~= self.engine then
    self.engine = engine
    self:kill_pool()
    self.bad_splits = {}
  end
  local t0 = uv.hrtime()

  if engine == "pdflatex" and self.opts.precompile_preamble then
    local parsed = self:get_parsed(text)
    local diff_line = self.base and Fast.diff_first_line(self.base.main_lines, parsed.raw_lines) or nil
    local fmt = self:format(text, engine, parsed, diff_line)
    if self.stopped then return end
    if fmt and fmt.ok and fmt.kind == "raw" and self:can_use_fast() then
      if self:compile_fast(text, t0, parsed, diff_line) then return end
      if self.stopped then return end
    end
  elseif engine == "lualatex" and self:can_use_fast() then
    local parsed = self:get_parsed(text)
    local diff_line = self.base and Fast.diff_first_line(self.base.main_lines, parsed.raw_lines) or nil
    if self:compile_fast(text, t0, parsed, diff_line) then return end
    if self.stopped then return end
  end
  self:compile_full(text, t0, false)
end

function C:cancel_settle()
  if self.settle_timer and not self.settle_timer:is_closing() then
    self.settle_timer:stop()
  end
  if self.waiting_settle then
    self.waiting_settle = false
    local wake = self.settle_wake
    self.settle_wake = nil
    if wake then wake(false) end
  end
  if self.settling then
    self.settle_cancelled = true
    if self.active_proc then
      pcall(self.active_proc.kill, self.active_proc, "sigkill")
    end
  end
end

function C:wait_for_settle_delay()
  local co = coroutine.running()
  self.waiting_settle = true
  self.settle_wake = function(proceed)
    self.waiting_settle = false
    self.settle_wake = nil
    local good, e = coroutine.resume(co, proceed)
    if not good then vim.notify("latex-preview: " .. tostring(e), vim.log.levels.ERROR) end
  end
  self.settle_timer:start(SETTLE_DELAY_MS, 0, vim.schedule_wrap(function()
    if self.settle_wake then self.settle_wake(not self.stopped and not self.dirty) end
  end))
  return coroutine.yield()
end

function C:note_edit(file, line)
  if file then self.edit_file = real(file) end
  if line then self.edit_line = line end
end

function C:note_cursor(file, line)
  if self.stopped or not file or not line then return end
  local rf = real(file)
  if not self:contains(rf) then return end
  self.cursor_file, self.cursor_line = rf, line
  if not self:can_use_fast() or #self.base.pages <= SHORT_DOC_PAGES then return end
  -- Debounce cursor movement before shifting checkpoint workers.
  self.cursor_timer:start(120, 0, vim.schedule_wrap(function()
    if self.stopped or self.busy or not self:can_use_fast() then return end
    local text = self.last_text or read(self.dir .. "/" .. self.name)
    if not text then return end
    local ckpt = self:compute_checkpoint(text, self.cursor_file, self.cursor_line)
    if ckpt and (not self.target_ckpt or ckpt.key ~= self.target_ckpt.key) then
      self:ensure_pool(text, self.cursor_file, self.cursor_line)
    end
  end))
end

-- One build at a time. Edits made during a build trigger exactly one more,
-- and immediately preempt any pending or running background settle build.
function C:request()
  self.dirty = true
  if self.stopped then return end
  if self.waiting_settle or self.settling then
    self:cancel_settle()
  end
  if self.busy then return end
  self.busy = true
  coroutine.wrap(function()
    while not self.stopped do
      if self.dirty then
        self.dirty = false
        local ok, err = xpcall(self.compile_once, debug.traceback, self)
        if not ok then vim.notify("latex-preview: " .. err, vim.log.levels.ERROR) end
      elseif self.settle_needed then
        local proceed = self:wait_for_settle_delay()
        if proceed and not self.stopped and not self.dirty and self.settle_needed then
          self.settling = true
          self.settle_cancelled = false
          local text = self:sync_buffers()
          self.last_text = text
          local ok, err = xpcall(self.compile_full, debug.traceback, self, text, uv.hrtime(), true)
          self.settling = false
          if not ok then vim.notify("latex-preview: " .. err, vim.log.levels.ERROR) end
        end
      else
        break
      end
    end
    self.busy = false
  end)()
end

function C:stop()
  self.stopped = true
  self.settle_needed = false
  self:cancel_settle()
  close_timer(self.settle_timer)
  close_timer(self.idle_timer)
  close_timer(self.cursor_timer)
  close_timer(self.pool_timer)
  if self.active_proc then
    pcall(self.active_proc.kill, self.active_proc, "sigkill")
    self.active_proc = nil
  end
  local aw = self.active_worker
  if aw then
    self.active_worker = nil
    aw:kill()
    Fast.remove_dir(aw.wdir)
  end
  self:kill_pool()
  for _, wdir in pairs(self.version_wdirs) do Fast.remove_dir(wdir) end
  self.version_wdirs = {}
end

return C
