-- Compiles unsaved buffers in a private build directory. The project directory
-- is TeX's working directory, so relative paths behave as usual, but all output
-- goes to the build directory.
local uv = vim.uv
local C = {}
C.__index = C

local AUX = { "aux", "toc", "lof", "lot", "out", "nav", "snm", "bcf" }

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

-- Must be called from a coroutine.
local function run(cmd, opts)
  local co = coroutine.running()
  local ok, err = pcall(vim.system, cmd, opts, vim.schedule_wrap(function(r)
    local good, e = coroutine.resume(co, r)
    if not good then vim.notify("latex-preview: " .. tostring(e), vim.log.levels.ERROR) end
  end))
  if not ok then return { code = 127, stdout = "", stderr = tostring(err) } end
  return coroutine.yield()
end
C.run = run

function C.new(main, opts, cb)
  local self = setmetatable({}, C)
  self.main = vim.fs.normalize(uv.fs_realpath(main) or main)
  self.root = vim.fs.dirname(self.main)
  -- TeX handles spaces in job names badly, so the build copy never has any.
  self.name = vim.fs.basename(self.main):gsub("%s", "_")
  self.job = self.name:gsub("%.[^.]*$", "")
  local dir = vim.fn.stdpath("cache") .. "/latex-preview/" .. vim.fn.sha256(self.main):sub(1, 16)
  vim.fn.mkdir(dir, "p")
  self.dir = vim.fs.normalize(uv.fs_realpath(dir))
  self.opts, self.cb = opts, cb
  self.overlay, self.good, self.version = {}, {}, 0
  -- \include writes chapter/foo.aux, so the subdirectories have to exist.
  for path in vim.fs.dir(self.root, { depth = 4, skip = function(d) return not d:match("^%.") end }) do
    if path:match("%.tex$") then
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

local function real(path) return vim.fs.normalize(uv.fs_realpath(path) or path) end

function C:to_build(path)
  path = real(path)
  if path == self.main then return self.dir .. "/" .. self.name end
  if not self:contains(path) then return path end
  local rel = path:sub(#self.root + 2)
  return self.overlay[rel] and (self.dir .. "/" .. rel) or path
end

function C:to_source(path)
  if path:sub(1, 1) ~= "/" then path = self.root .. "/" .. path end
  path = vim.fs.normalize((path:gsub("/%./", "/")))
  if path == self.dir .. "/" .. self.name then return self.main end
  if path:sub(1, #self.dir + 1) == self.dir .. "/" then
    return self.root .. "/" .. path:sub(#self.dir + 2)
  end
  return path
end

-- Copy unsaved buffers into the build directory, where TeX looks first.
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
    if not wanted[rel] then os.remove(self.dir .. "/" .. rel) end
  end
  self.overlay = {}
  for rel, text in pairs(wanted) do
    self.overlay[rel] = true
    local p = self.dir .. "/" .. rel
    if read(p) ~= text then write(p, text) end
  end
  write(self.dir .. "/" .. self.name, main_text)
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

function C:sysopts(tool)
  local function search(var) return self.dir .. ":" .. self.root .. ":" .. (vim.env[var] or "") .. ":" end
  return {
    cwd = self.root,
    text = false,
    timeout = self.opts.timeout,
    env = {
      TEXINPUTS = search("TEXINPUTS"), BIBINPUTS = search("BIBINPUTS"), BSTINPUTS = search("BSTINPUTS"),
      max_print_line = "10000",
      openout_any = tool and "a" or nil, -- bibtex is given an absolute path
    },
  }
end

-- Dump the preamble to a .fmt so that packages are not reloaded on every edit.
function C:format(text, engine)
  if not self.opts.precompile_preamble or engine ~= "pdflatex" then return nil end
  local preamble = text:match("^(.-)\\begin%s*{document}")
  if not preamble then return nil end
  local hash = vim.fn.sha256(preamble)
  local f = self.fmt
  if f and f.hash == hash then
    local fresh = true
    for path, s in pairs(f.deps) do
      -- An unsaved copy may have appeared, or gone, since the dump.
      if stamp(self:to_build(self:to_source(path))) ~= s then fresh = false break end
    end
    if fresh then return f.ok and self.dir .. "/latexpreview" or nil end
  end
  local r = run({ "pdflatex", "-ini", "-interaction=nonstopmode", "-halt-on-error", "-recorder",
    "-output-directory=" .. self.dir, "-jobname=latexpreview", "&pdflatex", "mylatexformat.ltx", self.dir .. "/" .. self.name }, self:sysopts())
  local deps = {}
  for path in (read(self.dir .. "/latexpreview.fls") or ""):gmatch("INPUT ([^\n]+)") do
    local src = self:to_source(path)
    if src ~= self.main and self:contains(src) then deps[path] = stamp(self:to_build(src)) end
  end
  self.fmt = { hash = hash, ok = r.code == 0, deps = deps }
  return self.fmt.ok and self.dir .. "/latexpreview" or nil
end

function C:aux_files()
  local files = {}
  for name in vim.fs.dir(self.dir, { depth = 4 }) do
    if vim.tbl_contains(AUX, name:match("%.(%w+)$")) then files[name] = read(self.dir .. "/" .. name) end
  end
  return files
end

function C:bibliography(aux)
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
    return false
  end
  for name in vim.fs.dir(self.root, { depth = 3 }) do
    if name:match("%.bib$") then key = key .. name .. stamp(self:to_build(self.root .. "/" .. name)) end
  end
  if key == self.bibkey then return false end
  self.bibkey = key
  local cmd = tool == "biber"
    and { "biber", "--input-directory=" .. self.dir, "--output-directory=" .. self.dir, self.job }
    or { "bibtex", self.dir .. "/" .. self.job }
  run(cmd, self:sysopts(true))
  return true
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

function C:publish(ms)
  local v = self.version + 1
  local pdf = self.dir .. "/view-" .. v .. ".pdf"
  if not uv.fs_copyfile(self:path("pdf"), pdf) then return end
  uv.fs_copyfile(self:path("synctex.gz"), self.dir .. "/view-" .. v .. ".synctex.gz")
  local info = run({ "pdfinfo", "-f", "1", "-l", "99999", pdf }, { text = true })
  local pages = {}
  for w, h in (info.stdout or ""):gmatch("Page%s+%d+ size:%s+([%d.]+) x ([%d.]+)") do
    pages[#pages + 1] = { tonumber(w), tonumber(h) }
  end
  if #pages == 0 then return end
  self.version = v
  for _, ext in ipairs({ ".pdf", ".synctex.gz" }) do os.remove(self.dir .. "/view-" .. (v - 2) .. ext) end
  self.cb.ready({ version = v, pages = pages, ms = ms, pdf = pdf })
end

function C:compile_once()
  local text = self:sync_buffers()
  local engine = engine_for(text, self.opts.engine)
  local t0 = uv.hrtime()
  local fmt = self:format(text, engine)
  for _ = 1, 4 do
    local cmd = { engine, "-interaction=nonstopmode", "-halt-on-error", "-file-line-error", "-synctex=1" }
    if self.opts.shell_escape then cmd[#cmd + 1] = "-shell-escape" end
    if fmt then cmd[#cmd + 1] = "-fmt=" .. fmt end
    cmd[#cmd + 1] = "-output-directory=" .. self.dir
    cmd[#cmd + 1] = "-jobname=" .. self.job
    cmd[#cmd + 1] = self.dir .. "/" .. self.name
    local r = run(cmd, self:sysopts())
    if self.stopped then return end
    if r.code ~= 0 then
      -- A halted run truncates the .aux files; put the last good ones back.
      for name in pairs(self:aux_files()) do
        if not self.good[name] then os.remove(self.dir .. "/" .. name) end
      end
      for name, data in pairs(self.good) do write(self.dir .. "/" .. name, data) end
      local log = r.code == 127 and r.stderr or ((r.stdout or "") .. "\n")
      if r.code == 124 then log = "\n! Compilation timed out\n" end
      self.cb.failed(parse_errors(self, log))
      return
    end
    local aux = self:aux_files()
    local changed = not vim.deep_equal(aux, self.good)
    self.good = aux
    self:publish(math.floor((uv.hrtime() - t0) / 1e6))
    local bib = self:bibliography(aux)
    if self.stopped or self.dirty or not (changed or bib) then return end
  end
end

-- One build at a time. Edits made during a build trigger exactly one more.
function C:request()
  self.dirty = true
  if self.busy or self.stopped then return end
  self.busy = true
  coroutine.wrap(function()
    while self.dirty and not self.stopped do
      self.dirty = false
      local ok, err = xpcall(self.compile_once, debug.traceback, self)
      if not ok then vim.notify("latex-preview: " .. err, vim.log.levels.ERROR) end
    end
    self.busy = false
  end)()
end

function C:stop() self.stopped = true end

return C
