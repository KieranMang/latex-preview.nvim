-- Persistent headless worker that renders PDF pages to SVG in-process using
-- Poppler (libpoppler-glib) + Cairo (libcairo) via LuaJIT FFI.
-- Protocol (stdin -> stdout):
--   Startup: prints "READY\n" (or "UNAVAILABLE <reason>\n" and exits 1).
--   Request: "<id>\t<page_1indexed>\t<abs_pdf_path>\n"
--   Reply:   "OK <id> <len>\n<len bytes>" or "ERR <id> <len>\n<len bytes>"
local ok_ffi, ffi = pcall(require, "ffi")
if not ok_ffi then
  io.stdout:write("UNAVAILABLE no_ffi\n")
  io.stdout:flush()
  os.exit(1)
end

ffi.cdef[[
  typedef struct _PopplerDocument PopplerDocument;
  typedef struct _PopplerPage PopplerPage;
  typedef struct _GError { uint32_t domain; int code; char *message; } GError;
  typedef struct _cairo_surface cairo_surface_t;
  typedef struct _cairo cairo_t;
  typedef int (*cairo_write_func_t)(void *closure, const unsigned char *data, unsigned int length);

  PopplerDocument *poppler_document_new_from_file(const char *uri, const char *password, GError **error);
  PopplerPage *poppler_document_get_page(PopplerDocument *document, int index);
  void poppler_page_get_size(PopplerPage *page, double *width, double *height);
  void poppler_page_render_for_printing(PopplerPage *page, cairo_t *cairo);
  void g_object_unref(void *object);
  void g_error_free(GError *error);

  cairo_surface_t *cairo_svg_surface_create_for_stream(cairo_write_func_t write_func, void *closure, double width_in_points, double height_in_points);
  void cairo_svg_surface_set_document_unit(cairo_surface_t *surface, int unit);
  cairo_t *cairo_create(cairo_surface_t *target);
  void cairo_show_page(cairo_t *cr);
  void cairo_destroy(cairo_t *cr);
  void cairo_surface_finish(cairo_surface_t *surface);
  void cairo_surface_destroy(cairo_surface_t *surface);
]]

local function try_load(candidates)
  for _, name in ipairs(candidates) do
    local ok, lib = pcall(ffi.load, name)
    if ok and lib then return lib end
  end
  return nil
end

local poppler = try_load({
  "poppler-glib",
  "libpoppler-glib.so.8",
  "libpoppler-glib.so",
  "/opt/homebrew/lib/libpoppler-glib.dylib",
  "/usr/local/lib/libpoppler-glib.dylib",
  "/opt/local/lib/libpoppler-glib.dylib",
})
local cairo = try_load({
  "cairo",
  "libcairo.so.2",
  "libcairo.so",
  "/opt/homebrew/lib/libcairo.dylib",
  "/usr/local/lib/libcairo.dylib",
  "/opt/local/lib/libcairo.dylib",
})

if not poppler or not cairo then
  io.stdout:write("UNAVAILABLE missing_libs\n")
  io.stdout:flush()
  os.exit(1)
end

-- Verify required symbols resolve cleanly.
local ok_sym = pcall(function()
  return poppler.poppler_document_new_from_file, poppler.poppler_page_render_for_printing,
    cairo.cairo_svg_surface_create_for_stream, cairo.cairo_surface_finish
end)
if not ok_sym then
  io.stdout:write("UNAVAILABLE missing_symbols\n")
  io.stdout:flush()
  os.exit(1)
end

local has_unit_fn = pcall(function() return cairo.cairo_svg_surface_set_document_unit end)
local CAIRO_SVG_UNIT_PT = 7

local function path_to_uri(path)
  local encoded = path:gsub("([^%w%-%._~/])", function(c)
    return ("%%%02X"):format(c:byte())
  end)
  return "file://" .. encoded
end

local chunks = {}
local write_cb = ffi.cast("cairo_write_func_t", function(_, data, len)
  chunks[#chunks + 1] = ffi.string(data, len)
  return 0
end)

local uv = vim and vim.uv or nil
local cached_path, cached_stamp, cached_doc

local function file_stamp(path)
  if not uv then return nil end
  local s = uv.fs_stat(path)
  return s and (s.mtime.sec .. "." .. s.mtime.nsec .. ":" .. s.size) or nil
end

local function open_doc(path)
  local st = file_stamp(path)
  if cached_doc ~= nil and cached_path == path and st ~= nil and cached_stamp == st then
    return cached_doc
  end
  if cached_doc ~= nil then
    poppler.g_object_unref(cached_doc)
    cached_doc, cached_path, cached_stamp = nil, nil, nil
  end
  local err = ffi.new("GError*[1]")
  local doc = poppler.poppler_document_new_from_file(path_to_uri(path), nil, err)
  if doc == nil then
    local msg = err[0] ~= nil and ffi.string(err[0].message) or "failed to open pdf"
    if err[0] ~= nil then poppler.g_error_free(err[0]) end
    return nil, msg
  end
  cached_doc, cached_path, cached_stamp = doc, path, st
  return doc
end

local function render(path, page_num)
  local doc, err = open_doc(path)
  if not doc then return nil, err end
  local page = poppler.poppler_document_get_page(doc, page_num - 1)
  if page == nil then return nil, "no such page" end

  local w, h = ffi.new("double[1]"), ffi.new("double[1]")
  poppler.poppler_page_get_size(page, w, h)
  chunks = {}
  local surf = cairo.cairo_svg_surface_create_for_stream(write_cb, nil, w[0], h[0])
  if has_unit_fn then
    cairo.cairo_svg_surface_set_document_unit(surf, CAIRO_SVG_UNIT_PT)
  end
  local cr = cairo.cairo_create(surf)
  poppler.poppler_page_render_for_printing(page, cr)
  cairo.cairo_show_page(cr)
  cairo.cairo_destroy(cr)
  cairo.cairo_surface_finish(surf)
  cairo.cairo_surface_destroy(surf)
  poppler.g_object_unref(page)
  return table.concat(chunks)
end

-- Pre-initialize Fontconfig asynchronously before announcing READY so the very
-- first render of an unembedded preview pays zero Fontconfig cold-start cost.
if os.getenv("FONTCONFIG_FILE") then
  pcall(function()
    ffi.cdef[[
      typedef struct _FcConfig FcConfig;
      int FcInit(void);
    ]]
    local fc = try_load({
      "fontconfig",
      "libfontconfig.so.1",
      "libfontconfig.so",
      "/opt/homebrew/lib/libfontconfig.dylib",
      "/usr/local/lib/libfontconfig.dylib",
      "/opt/local/lib/libfontconfig.dylib",
    })
    if fc then fc.FcInit() end
  end)
end

io.stdout:write("READY\n")
io.stdout:flush()

while true do
  local line = io.stdin:read("*l")
  if not line then break end
  local id, pg_s, path = line:match("^(%d+)\t(%d+)\t(.+)$")
  if id and pg_s and path then
    local ok, svg, err = pcall(render, path, tonumber(pg_s))
    if ok and svg then
      io.stdout:write(("OK %s %d\n"):format(id, #svg))
      io.stdout:write(svg)
      io.stdout:flush()
    else
      local msg = tostring(not ok and svg or err or "render failed")
      io.stdout:write(("ERR %s %d\n"):format(id, #msg))
      io.stdout:write(msg)
      io.stdout:flush()
    end
  end
end

if cached_doc ~= nil then poppler.g_object_unref(cached_doc) end
os.exit(0)
