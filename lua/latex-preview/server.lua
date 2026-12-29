-- Small HTTP + server-sent-events server, bound to loopback only. Every URL
-- carries a random token so that other web pages cannot talk to it.
local uv = vim.uv
local S = {}
S.__index = S

function S.new(handler)
  local self = setmetatable({ handler = handler, streams = {} }, S)
  self.token = (uv.random(16):gsub(".", function(c) return ("%02x"):format(c:byte()) end))
  self.tcp = assert(uv.new_tcp())
  assert(self.tcp:bind("127.0.0.1", 0))
  self.port = self.tcp:getsockname().port
  assert(self.tcp:listen(64, function(err)
    if not err then self:accept() end
  end))
  self.url = ("http://127.0.0.1:%d/%s/"):format(self.port, self.token)
  return self
end

local function close(sock)
  if not sock:is_closing() then sock:close() end
end

function S:accept()
  local sock = assert(uv.new_tcp())
  self.tcp:accept(sock)
  pcall(sock.nodelay, sock, true)
  local buf, handled = "", false
  sock:read_start(function(err, chunk)
    if err or not chunk then
      self.streams[sock] = nil
      return close(sock)
    end
    if handled then return end
    buf = buf .. chunk
    if #buf > 65536 then return close(sock) end
    if not buf:find("\r\n\r\n", 1, true) then return end
    handled = true
    local target = buf:match("^GET (%S+) HTTP")
    local host = buf:match("\r\n[Hh][Oo][Ss][Tt]:%s*([^\r\n]+)")
    local prefix = "/" .. self.token .. "/"
    vim.schedule(function()
      if host ~= "127.0.0.1:" .. self.port or not target or target:sub(1, #prefix) ~= prefix then
        return self:reply(sock, 404, "text/plain", "not found")
      end
      local path, query = target:sub(#prefix + 1):match("^([^?]*)%??(.*)$")
      local args = {}
      for k, v in query:gmatch("([%w_]+)=([^&]*)") do args[k] = v end
      if path == "events" then
        sock:write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\n\r\n")
        self.streams[sock] = true
        self.handler("connected", args, function(ev, data) self:push(sock, ev, data) end)
      else
        self.handler(path, args, function(code, ctype, body) self:reply(sock, code, ctype, body) end)
      end
    end)
  end)
end

function S:reply(sock, code, ctype, body)
  if sock:is_closing() then return end
  sock:write(("HTTP/1.1 %d X\r\nContent-Type: %s\r\nContent-Length: %d\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n")
    :format(code, ctype, #body) .. body, function() close(sock) end)
end

function S:push(sock, event, data)
  if sock:is_closing() then return end
  sock:write(("event: %s\ndata: %s\n\n"):format(event, vim.json.encode(data)))
end

function S:broadcast(event, data)
  if not next(self.streams) then return end
  local frame = ("event: %s\ndata: %s\n\n"):format(event, vim.json.encode(data))
  for sock in pairs(self.streams) do
    if not sock:is_closing() then sock:write(frame) end
  end
end

-- Stream raw multi-line SSE data without JSON-escaping large SVG payloads.
function S:broadcast_page(version, page, svg)
  if not next(self.streams) then return end
  local frame = "event: page\ndata: " .. tostring(version) .. " " .. tostring(page)
    .. "\ndata: " .. svg:gsub("\r?\n", "\ndata: ") .. "\n\n"
  for sock in pairs(self.streams) do
    if not sock:is_closing() then sock:write(frame) end
  end
end

function S:stop()
  for sock in pairs(self.streams) do close(sock) end
  self.streams = {}
  close(self.tcp)
end

return S
