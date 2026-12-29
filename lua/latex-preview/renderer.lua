-- Renders PDF pages to SVG. Uses a persistent headless LuaJIT FFI worker
-- (libpoppler-glib + libcairo) for ~2-5 ms renders, with transparent fallback
-- to `pdftocairo -svg` if the shared libraries or FFI are unavailable.
local uv = vim.uv
local R = {}
R.__index = R

local function close_handle(h)
  if h and not h:is_closing() then h:close() end
end

local function build_env(overrides)
  local env = vim.fn.environ()
  for k, v in pairs(overrides or {}) do env[k] = v end
  local out = {}
  for k, v in pairs(env) do
    if v ~= nil then out[#out + 1] = k .. "=" .. tostring(v) end
  end
  return out
end

function R.new(cache_dir, fontconfig_file)
  local self = setmetatable({
    cache_dir = cache_dir,
    fontconfig_file = fontconfig_file,
    mode = "cli", -- switches to "ffi" once persistent worker prints READY
    seq = 0,
    pending = {},
    cli_procs = {},
    buf = "",
    stopped = false,
  }, R)
  self:_spawn_worker()
  return self
end

function R:_spawn_worker()
  if self.stopped then return end
  local worker = vim.api.nvim_get_runtime_file("lua/latex-preview/render_worker.lua", false)[1]
  if not worker or vim.v.progpath == "" then return end

  local stdin = assert(uv.new_pipe(false))
  local stdout = assert(uv.new_pipe(false))
  local stderr = assert(uv.new_pipe(false))
  self.stdin, self.stdout, self.stderr = stdin, stdout, stderr
  self.buf = ""
  self.mode = "cli"

  local state_dir = (self.cache_dir or vim.fn.stdpath("cache")) .. "/render-worker"
  vim.fn.mkdir(state_dir, "p")

  local env_ovr = {
    XDG_STATE_HOME = state_dir,
    XDG_DATA_HOME = state_dir,
    XDG_CONFIG_HOME = state_dir,
    XDG_CACHE_HOME = state_dir,
  }
  if self.fontconfig_file then env_ovr.FONTCONFIG_FILE = self.fontconfig_file end

  local my_proc
  local proc, pid = uv.spawn(vim.v.progpath, {
    args = { "--clean", "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", worker },
    env = build_env(env_ovr),
    stdio = { stdin, stdout, stderr },
  }, vim.schedule_wrap(function()
    if self.proc == my_proc then
      self:_on_worker_exit()
    else
      close_handle(my_proc)
    end
  end))
  my_proc = proc

  if not proc then
    close_handle(stdin); close_handle(stdout); close_handle(stderr)
    return
  end

  self.proc, self.pid = proc, pid
  stdout:read_start(vim.schedule_wrap(function(err, chunk)
    if err or not chunk or self.proc ~= my_proc then return end
    self:_on_stdout(chunk)
  end))
  stderr:read_start(function() end)
end

-- Reload the FFI worker (and CLI fallback env) when fonts.conf is created or updated.
function R:set_fontconfig(path, content_hash)
  if self.stopped or not path then return end
  local sig = path .. ":" .. (content_hash or "")
  if self.fontconfig_sig == sig then return end
  self.fontconfig_file = path
  self.fontconfig_sig = sig
  if not self.disabled_ffi then
    self:_kill_worker()
    self:_spawn_worker()
  end
end

function R:_on_stdout(chunk)
  if self.stopped then return end
  self.buf = self.buf .. chunk

  if self.mode ~= "ffi" then
    local nl = self.buf:find("\n", 1, true)
    if not nl then return end
    local line = self.buf:sub(1, nl - 1):gsub("\r$", "")
    self.buf = self.buf:sub(nl + 1)
    if line == "READY" then
      self.mode = "ffi"
    else
      self.disabled_ffi = true
      self:_kill_worker()
      return
    end
  end

  while true do
    local nl = self.buf:find("\n", 1, true)
    if not nl then break end
    local header = self.buf:sub(1, nl - 1):gsub("\r$", "")
    local kind, id_s, len_s = header:match("^(%u+) (%d+) (%d+)$")
    if not kind then
      -- Corrupted framing: fall back to CLI permanently for this session.
      self:_kill_worker()
      return
    end
    local len = tonumber(len_s)
    if #self.buf < nl + len then break end
    local payload = self.buf:sub(nl + 1, nl + len)
    self.buf = self.buf:sub(nl + len + 1)

    local id = tonumber(id_s)
    local req = self.pending[id]
    self.pending[id] = nil
    if req then
      if kind == "OK" then
        req.cb(true, payload)
      else
        -- Transparently retry failed FFI render via pdftocairo.
        self:_render_cli(req.pdf, req.page, req.cb)
      end
    end
  end
end

function R:_on_worker_exit()
  close_handle(self.stdin)
  close_handle(self.stdout)
  close_handle(self.stderr)
  close_handle(self.proc)
  self.mode = "cli"
  if self.stopped then return end
  -- Retry any in-flight FFI requests via pdftocairo so callers never hang.
  local left = self.pending
  self.pending = {}
  for _, req in pairs(left) do
    self:_render_cli(req.pdf, req.page, req.cb)
  end
end

function R:_kill_worker()
  self.mode = "cli"
  close_handle(self.stdin)
  close_handle(self.stdout)
  close_handle(self.stderr)
  local proc, pid = self.proc, self.pid
  self.proc, self.pid = nil, nil
  if proc and not proc:is_closing() then
    pcall(proc.kill, proc, "sigkill")
  end
  if pid then
    pcall(uv.kill, pid, "sigkill")
  end
  local left = self.pending
  self.pending = {}
  if not self.stopped then
    for _, req in pairs(left) do
      self:_render_cli(req.pdf, req.page, req.cb)
    end
  end
end

function R:_render_cli(pdf, page, cb)
  if self.stopped then return cb(false, "stopped") end
  local opts = self.fontconfig_file and { env = { FONTCONFIG_FILE = self.fontconfig_file } } or {}
  local proc
  proc = vim.system(
    { "pdftocairo", "-svg", "-f", tostring(page), "-l", tostring(page), pdf, "-" },
    opts,
    vim.schedule_wrap(function(o)
      if proc then self.cli_procs[proc] = nil end
      if self.stopped then return end
      if o.code ~= 0 then
        cb(false, o.stderr or "")
      else
        cb(true, o.stdout)
      end
    end)
  )
  if proc then self.cli_procs[proc] = true end
end

function R:render(pdf, page, cb)
  if self.stopped then return cb(false, "stopped") end
  if self.mode == "ffi" and self.stdin and not self.stdin:is_closing() then
    self.seq = self.seq + 1
    local id = self.seq
    self.pending[id] = { pdf = pdf, page = page, cb = cb }
    self.stdin:write(("%d\t%d\t%s\n"):format(id, page, pdf))
    return
  end
  self:_render_cli(pdf, page, cb)
end

function R:stop()
  self.stopped = true
  self:_kill_worker()
  for proc in pairs(self.cli_procs) do pcall(proc.kill, proc, "sigkill") end
  self.cli_procs = {}
end

return R
