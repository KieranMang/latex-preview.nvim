-- Fast incremental compilation helpers for pdfLaTeX:
--   * Preamble/body splitting and safe top-level checkpoint scanning
--   * Uncompressed .synctex indexing (O(log N) line -> page lookup, zero subprocesses)
--   * Minimal pdftex.map generation (avoids parsing 4.5 MB stock map on warmup)
--   * Pre-warmed pdflatex worker pool paused on stdin after format + prefix
local uv = vim.uv
local F = {}

local stock_map_path
local stock_map_checked = false
local stock_map_lines

-- Core font prefixes always included in fast.map so common formatting changes
-- (\textbf, \emph, \mathbb, \mathcal, \texttt, etc.) never miss the font map.
local CORE_FONT_PREFIXES = {
  "cm", "lm", "ec", "msam", "msbm", "eu", "ptm", "phv", "pcr", "psyr", "pzdr",
}

local VERBATIM_ENVS = {
  verbatim = true, ["verbatim*"] = true, lstlisting = true, minted = true,
  comment = true, filecontents = true, ["filecontents*"] = true,
}

local DANGLING_CMDS = {
  def = true, edef = true, gdef = true, xdef = true, let = true,
  expandafter = true, noexpand = true, newcommand = true,
  renewcommand = true, providecommand = true,
}

local function close_handle(h)
  if h and not h:is_closing() then h:close() end
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function write_file(path, data)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "wb"))
  f:write(data)
  f:close()
end

local function build_env(overrides)
  local env = vim.fn.environ()
  for k, v in pairs(overrides or {}) do
    env[k] = v
  end
  local out = {}
  for k, v in pairs(env) do
    if v ~= nil then out[#out + 1] = k .. "=" .. tostring(v) end
  end
  return out
end

-- Strip comments (unescaped %) and inline \verb<c>...<c> from a single line.
local function strip_line(line)
  -- Remove \verb*?<delim>...<delim> so its delimiters/braces/% are not miscounted.
  local cleaned = line:gsub("\\verb%*?(.)(.-)%1", "")
  local i, len = 1, #cleaned
  while i <= len do
    local b = cleaned:byte(i)
    if b == 92 then -- backslash
      i = i + 2
    elseif b == 37 then -- '%'
      return cleaned:sub(1, i - 1)
    else
      i = i + 1
    end
  end
  return cleaned
end

-- Split text into 1-indexed array of lines (without trailing newline).
function F.split_lines(text)
  local lines = {}
  if text == "" then return lines end
  local pos = 1
  local len = #text
  while pos <= len do
    local nl = text:find("\n", pos, true)
    if nl then
      local l = text:sub(pos, nl - 1)
      if l:sub(-1) == "\r" then l = l:sub(1, -2) end
      lines[#lines + 1] = l
      pos = nl + 1
    else
      local l = text:sub(pos)
      if l:sub(-1) == "\r" then l = l:sub(1, -2) end
      lines[#lines + 1] = l
      break
    end
  end
  return lines
end

-- Locate the first uncommented \begin{document}.
-- Returns:
--   preamble       string strictly before \begin{document}
--   body_lines     1-indexed line array with exact source line numbers:
--                  lines 1..(begin_line-1) are "%", line begin_line has text after \begin{document}
--   body_start     first 1-indexed line of body content (begin_line if same-line text, else begin_line + 1)
--   begin_line     1-indexed line number containing \begin{document}
function F.split_preamble_body(text)
  local lines = F.split_lines(text)
  local in_verbatim = nil
  for i, raw in ipairs(lines) do
    local code = strip_line(raw)
    if in_verbatim then
      if code:find("\\end%s*{%s*" .. vim.pesc(in_verbatim) .. "%s*}") then
        in_verbatim = nil
      end
    else
      local s, e = code:find("\\begin%s*{%s*document%s*}")
      if s then
        local pre_parts = {}
        for j = 1, i - 1 do pre_parts[j] = lines[j] end
        local before_on_line = raw:sub(1, s - 1)
        if before_on_line ~= "" then pre_parts[#pre_parts + 1] = before_on_line end
        local preamble = table.concat(pre_parts, "\n") .. "\n"

        local after_on_line = raw:sub(e + 1)
        local body_lines = {}
        for j = 1, i - 1 do body_lines[j] = "%" end
        local body_start
        if after_on_line:match("^%s*$") then
          body_lines[i] = "%"
          body_start = i + 1
        else
          body_lines[i] = after_on_line
          body_start = i
        end
        for j = i + 1, #lines do body_lines[j] = lines[j] end
        return preamble, body_lines, body_start, i, lines
      end
      for env in code:gmatch("\\begin%s*{%s*([^}%s]+)%s*}") do
        if VERBATIM_ENVS[env] then in_verbatim = env end
      end
    end
  end
  return nil
end

-- Find safe top-level checkpoint split lines (1-indexed) in body_lines starting at body_start.
-- A split at line L means prefix = lines[body_start .. L-1], suffix = lines[L .. #lines].
function F.find_safe_splits(body_lines, body_start)
  local safe = {}
  local brace_depth = 0
  local env_depth = 0
  local math_depth = 0
  local dollar_math = false
  local in_verbatim = nil
  local end_doc_line = #body_lines

  local function is_structural(code)
    return code:match("^%s*\\chapter[%s*{%[]")
      or code:match("^%s*\\section[%s*{%[]")
      or code:match("^%s*\\subsection[%s*{%[]")
      or code:match("^%s*\\subsubsection[%s*{%[]")
      or code:match("^%s*\\paragraph[%s*{%[]")
      or code:match("^%s*\\newpage")
      or code:match("^%s*\\clearpage")
      or code:match("^%s*\\cleardoublepage")
      or code:match("^%s*\\pagebreak")
      or code:match("^%s*\\include%s*{")
      or code:match("^%s*\\input%s*{")
      or code:match("^%s*\\bibliographystyle%s*{")
      or code:match("^%s*\\bibliography%s*{")
      or code:match("^%s*\\printbibliography")
  end

  local prev_blank = true
  local prev_dangling = false

  for i = body_start, #body_lines do
    local raw = body_lines[i]
    local code = strip_line(raw)

    if not in_verbatim and code:find("\\end%s*{%s*document%s*}") then
      end_doc_line = i
      break
    end

    if not in_verbatim and brace_depth == 0 and env_depth == 0 and math_depth == 0 and not dollar_math and not prev_dangling then
      if i == body_start or prev_blank or is_structural(code) then
        safe[i] = true
      end
    end

    if in_verbatim then
      if code:find("\\end%s*{%s*" .. vim.pesc(in_verbatim) .. "%s*}") then
        in_verbatim = nil
      end
      prev_blank = false
      prev_dangling = false
    else
      -- Track verbatim / environments
      for env in code:gmatch("\\begin%s*{%s*([^}%s]+)%s*}") do
        if env ~= "document" then
          if VERBATIM_ENVS[env] then
            in_verbatim = env
          else
            env_depth = env_depth + 1
          end
        end
      end
      for env in code:gmatch("\\end%s*{%s*([^}%s]+)%s*}") do
        if env ~= "document" and not VERBATIM_ENVS[env] then
          env_depth = math.max(0, env_depth - 1)
        end
      end

      -- Track braces and \[ \] / $$
      local pos, len = 1, #code
      while pos <= len do
        local ch = code:byte(pos)
        if ch == 92 then -- backslash
          local nxt = code:byte(pos + 1)
          if nxt == 91 then -- \[
            math_depth = math_depth + 1
          elseif nxt == 93 then -- \]
            math_depth = math.max(0, math_depth - 1)
          end
          pos = pos + 2
        elseif ch == 123 then -- {
          brace_depth = brace_depth + 1
          pos = pos + 1
        elseif ch == 125 then -- }
          brace_depth = math.max(0, brace_depth - 1)
          pos = pos + 1
        elseif ch == 36 and code:byte(pos + 1) == 36 then -- $$
          dollar_math = not dollar_math
          pos = pos + 2
        else
          pos = pos + 1
        end
      end

      prev_blank = (raw:match("^%s*$") ~= nil)
      local tail_cmd = code:match("\\([a-zA-Z@]+)%s*$")
      prev_dangling = tail_cmd ~= nil and DANGLING_CMDS[tail_cmd] == true
    end
  end

  return safe, end_doc_line
end

-- Resolve a TeX \input{arg} or \include{arg} path relative to root.
local function resolve_tex_input(root, arg)
  arg = vim.trim(arg):gsub('^"(.*)"$', "%1")
  if arg == "" then return nil end
  local base = arg:sub(1, 1) == "/" and arg or (root .. "/" .. arg)
  local candidates = { base }
  if not base:match("%.tex$") then candidates[#candidates + 1] = base .. ".tex" end
  for _, p in ipairs(candidates) do
    local norm = vim.fs.normalize(uv.fs_realpath(p) or p)
    if uv.fs_stat(norm) then return norm end
  end
  return vim.fs.normalize(base:match("%.tex$") and base or (base .. ".tex"))
end

-- Find first line >= body_start in body_lines that inputs/includes target_file.
-- Returns line_num, is_standalone_input (true only when the line is solely \input{...}).
function F.find_include_line(body_lines, body_start, root, target_file)
  target_file = vim.fs.normalize(uv.fs_realpath(target_file) or target_file)
  for i = body_start, #body_lines do
    local code = strip_line(body_lines[i])
    local solo = code:match("^%s*\\input%s*{([^}]+)}%s*$")
    if solo and resolve_tex_input(root, solo) == target_file then
      return i, true
    end
    for arg in code:gmatch("\\input%s*{([^}]+)}") do
      if resolve_tex_input(root, arg) == target_file then return i, false end
    end
    for arg in code:gmatch("\\include%s*{([^}]+)}") do
      if resolve_tex_input(root, arg) == target_file then return i, false end
    end
  end
  return nil, false
end

-- Find all source paths referenced by \input / \include in lines[from..to].
function F.collect_includes(body_lines, from_line, to_line, root)
  local out, seen = {}, {}
  for i = from_line, to_line do
    local l = body_lines[i]
    if l then
      local code = strip_line(l)
      for arg in code:gmatch("\\input%s*{([^}]+)}") do
        local p = resolve_tex_input(root, arg)
        if p and not seen[p] then seen[p] = true; out[#out + 1] = p end
      end
      for arg in code:gmatch("\\include%s*{([^}]+)}") do
        local p = resolve_tex_input(root, arg)
        if p and not seen[p] then seen[p] = true; out[#out + 1] = p end
      end
    end
  end
  return out
end

-- Return 1-indexed first line where old_lines and new_lines differ, or nil if equal.
function F.diff_first_line(old_lines, new_lines)
  if not old_lines then return 1 end
  local n = math.min(#old_lines, #new_lines)
  for i = 1, n do
    if old_lines[i] ~= new_lines[i] then return i end
  end
  if #old_lines ~= #new_lines then return n + 1 end
  return nil
end

-- Parse an uncompressed .synctex file into a fast in-memory line <-> page index.
function F.parse_synctex(synctex_path, to_source, contains, main_file)
  local data = read_file(synctex_path)
  if not data then return nil end

  local id_to_src = {}
  local by_file = {}      -- src -> { [line] = min_page }
  local page_min_file = {} -- src -> { [page] = min_line }
  local cur_page = nil

  for line in data:gmatch("[^\r\n]+") do
    local c = line:byte(1)
    if c == 73 and line:sub(1, 6) == "Input:" then -- 'I'
      local id, path = line:match("^Input:(%d+):(.+)$")
      if id and path then
        local src = to_source(path)
        if src == main_file or contains(src) then
          id_to_src[id] = src
        end
      end
    elseif c == 123 then -- '{'
      cur_page = tonumber(line:sub(2))
    elseif c == 125 then -- '}'
      cur_page = nil
    elseif cur_page then
      -- Node records start with [ ( h v x k g $
      if c == 91 or c == 40 or c == 104 or c == 118 or c == 120 or c == 107 or c == 103 or c == 36 then
        local id, lnum = line:match("^.(%d+),(%d+)[:,]")
        if id and lnum then
          local src = id_to_src[id]
          if src then
            lnum = tonumber(lnum)
            if lnum and lnum > 0 then
              local tbl = by_file[src]
              if not tbl then tbl = {}; by_file[src] = tbl end
              if not tbl[lnum] or cur_page < tbl[lnum] then
                tbl[lnum] = cur_page
              end
              local pm = page_min_file[src]
              if not pm then pm = {}; page_min_file[src] = pm end
              if not pm[cur_page] or lnum < pm[cur_page] then
                pm[cur_page] = lnum
              end
            end
          end
        end
      end
    end
  end

  local sorted_by_file = {}
  for src, tbl in pairs(by_file) do
    local arr = {}
    for lnum, pg in pairs(tbl) do arr[#arr + 1] = { lnum, pg } end
    table.sort(arr, function(a, b) return a[1] < b[1] end)
    sorted_by_file[src] = arr
  end

  local map = {
    by_file = by_file,
    sorted = sorted_by_file,
    page_min_file = page_min_file,
    page_min_main = page_min_file[main_file] or {},
  }

  function map:page_for(src, lnum)
    local tbl = self.by_file[src]
    if tbl and tbl[lnum] then return tbl[lnum] end
    local arr = self.sorted[src]
    if not arr or #arr == 0 then return nil end
    -- Binary search for largest entry with line <= lnum
    local lo, hi, best = 1, #arr, nil
    while lo <= hi do
      local mid = math.floor((lo + hi) / 2)
      if arr[mid][1] <= lnum then
        best = mid
        lo = mid + 1
      else
        hi = mid - 1
      end
    end
    if best then return arr[best][2] end
    return arr[1][2]
  end

  function map:main_line_for_page(page)
    return self.page_min_main[page]
  end

  function map:line_for_page(src, page)
    local pm = self.page_min_file[src]
    return pm and pm[page] or nil
  end

  return map
end

-- Choose a safe split_line in a file (main.tex or an included file) before target_line/target_page.
function F.choose_file_checkpoint(start_line, safe_splits, synctex_map, src_file, target_line, target_page)
  if not target_line or target_line <= start_line then return start_line end
  local limit = target_line
  if synctex_map and target_page and target_page > 1 then
    local p_start = synctex_map:line_for_page(src_file, target_page)
    if p_start and p_start <= limit then
      limit = p_start
    end
  end
  for l = limit, start_line, -1 do
    if safe_splits[l] then return l end
  end
  return start_line
end

-- Choose a safe split_line in main.tex strictly before the edited/cursor region.
function F.choose_checkpoint(body_start, safe_splits, synctex_map, target_line, target_page)
  if not target_line or target_line <= body_start then return body_start end
  if target_page and target_page <= 2 then return body_start end

  local limit = target_line
  if synctex_map and target_page and target_page > 2 then
    local p_start = synctex_map:main_line_for_page(target_page)
    if p_start and p_start <= limit then
      limit = p_start
    end
  end

  for l = limit, body_start, -1 do
    if safe_splits[l] then return l end
  end
  return body_start
end

-- Parse LP_PAGE:<phys>:<w_pt>pt:<h_pt>pt lines emitted by our shipout/before hook.
-- Returns list of { page = phys, w = bp_w, h = bp_h }.
function F.parse_lp_pages(stdout)
  local out = {}
  if not stdout then return out end
  local factor = 72 / 72.27
  for p, w, h in stdout:gmatch("LP_PAGE:(%d+):([%d.]+)pt:([%d.]+)pt") do
    local wn, hn = tonumber(w), tonumber(h)
    if wn and hn and wn > 0 and hn > 0 then
      out[#out + 1] = { page = tonumber(p), w = wn * factor, h = hn * factor }
    end
  end
  return out
end

-- Extract font filenames referenced in a pdflatex log or stdout.
function F.extract_fonts(text, into)
  local fonts = into or {}
  local added = false
  if not text then return fonts, false end
  for name in text:gmatch("([%w_%-]+%.pfb)") do
    if not fonts[name] then fonts[name] = true; added = true end
  end
  for name in text:gmatch("([%w_%-]+%.ttf)") do
    if not fonts[name] then fonts[name] = true; added = true end
  end
  for name in text:gmatch("([%w_%-]+%.otf)") do
    if not fonts[name] then fonts[name] = true; added = true end
  end
  for name in text:gmatch("([%w_%-]+%.enc)") do
    if not fonts[name] then fonts[name] = true; added = true end
  end
  return fonts, added
end

-- Locate and cache stock pdftex.map once (must be called from a coroutine).
function F.ensure_stock_map(run_fn)
  if stock_map_checked then return stock_map_path end
  stock_map_checked = true
  local r = run_fn({ "kpsewhich", "pdftex.map" }, { text = true })
  local p = r and r.code == 0 and vim.trim(r.stdout or "") or ""
  if p ~= "" and uv.fs_stat(p) then
    stock_map_path = p
    local content = read_file(p)
    if content then
      stock_map_lines = F.split_lines(content)
    end
  end
  return stock_map_path
end

-- Write a small pdftex.map in dir/fontmap/pdftex.map containing core fonts + document fonts,
-- plus an unembedded noemb/pdftex.map + per-font .enc + Fontconfig fonts.conf for fast previews.
local function xml_escape(s)
  return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end

-- Extract absolute .pfb paths logged by pdflatex (requires max_print_line=10000).
function F.extract_pfb_paths(text, into)
  local out = into or {}
  local added = false
  if not text then return out, false end
  for abs in text:gmatch("<(/[^>\r\n]+%.pfb)>") do
    local base = vim.fs.basename(abs)
    if base and not out[base] and uv.fs_stat(abs) then
      out[base] = abs
      added = true
    end
  end
  return out, added
end

-- Extract the 256-slot builtin /Encoding vector and /FontName from a Type 1 .pfb ASCII header.
local function parse_pfb_encoding(abs_path)
  local f = io.open(abs_path, "rb")
  if not f then return nil end
  local head = f:read(16384)
  f:close()
  if not head then return nil end
  local ps_name = head:match("/FontName%s+/([^%s/%[%]()<>]+)")
  if not ps_name then return nil end
  local slots = {}
  local count = 0
  for idx_s, gname in head:gmatch("dup%s+(%d+)%s+/([^%s/%[%]()<>]+)%s+put") do
    local idx = tonumber(idx_s)
    if idx and idx >= 0 and idx < 256 then
      slots[idx] = gname
      count = count + 1
    end
  end
  if count < 10 then return nil end
  return ps_name, slots
end

function F.write_fast_map(dir, fonts, pfb_paths, include_sys_fonts)
  if not stock_map_lines then return nil, nil, nil, nil end
  local out = {}
  local font_list = {}
  for name in pairs(fonts or {}) do font_list[#font_list + 1] = name end

  for _, line in ipairs(stock_map_lines) do
    local keep = false
    for _, pref in ipairs(CORE_FONT_PREFIXES) do
      if line:sub(1, #pref) == pref then keep = true; break end
    end
    if not keep and #font_list > 0 then
      for _, fname in ipairs(font_list) do
        if line:find(fname, 1, true) then keep = true; break end
      end
    end
    if keep then out[#out + 1] = line end
  end
  if #out == 0 then return nil, nil, nil, nil end
  local map_dir = dir .. "/fontmap"
  write_file(map_dir .. "/pdftex.map", table.concat(out, "\n") .. "\n")

  -- Build unembedded noemb/pdftex.map + .enc + minimal fonts.conf for known clean Type 1 .pfb fonts.
  -- Symlinking only the document's .pfb files into a tiny directory and omitting system font
  -- directories keeps Poppler's Fontconfig lookup at ~0.2 ms instead of ~30 ms per page.
  local noemb_dir, fonts_conf, fonts_conf_hash = nil, nil, nil
  if pfb_paths and next(pfb_paths) then
    local ndir = map_dir .. "/noemb"
    local pfb_dir = ndir .. "/pfbs"
    vim.fn.mkdir(pfb_dir, "p")
    local enc_by_pfb = {}
    local ps_to_link = {}
    for base, abs in pairs(pfb_paths) do
      local ps_name, slots = parse_pfb_encoding(abs)
      if ps_name and slots then
        local stem = base:gsub("%.pfb$", "")
        local enc_name = "lp_" .. stem .. ".enc"
        local enc_path = ndir .. "/" .. enc_name
        if not uv.fs_stat(enc_path) then
          local ep = { "/LP_" .. stem .. " [" }
          for i = 0, 255 do ep[#ep + 1] = "/" .. (slots[i] or ".notdef") end
          ep[#ep + 1] = "] def\n"
          write_file(enc_path, table.concat(ep, "\n"))
        end
        local link_path = pfb_dir .. "/" .. base
        if not uv.fs_lstat(link_path) then
          local ok = uv.fs_symlink(abs, link_path)
          if not ok then pcall(uv.fs_copyfile, abs, link_path) end
        end
        enc_by_pfb[base] = { enc = enc_name, ps = ps_name }
        ps_to_link[ps_name] = link_path
      end
    end

    if next(enc_by_pfb) then
      local no_lines = {}
      for _, line in ipairs(out) do
        -- Only unembed clean single-PFB lines without PostScript transforms ("..."), an encoding or .ttf/.otf.
        local pfb = (not line:find('"', 1, true)) and (not line:find(".enc", 1, true)) and (not line:find("<<", 1, true)) and line:match("<([^%s]+%.pfb)")
        local info = pfb and enc_by_pfb[pfb]
        if info then
          local tfm, ps = line:match("^(%S+)%s+(%S+)")
          if tfm and ps == info.ps then
            no_lines[#no_lines + 1] = ("%s %s 34 <%s"):format(tfm, ps, info.enc)
          else
            no_lines[#no_lines + 1] = line
          end
        else
          no_lines[#no_lines + 1] = line
        end
      end
      write_file(ndir .. "/pdftex.map", table.concat(no_lines, "\n") .. "\n")

      local fc_cache = map_dir .. "/fccache"
      vim.fn.mkdir(fc_cache, "p")
      local fc = {
        '<?xml version="1.0"?>',
        '<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">',
        "<fontconfig>",
        "  <cachedir>" .. xml_escape(fc_cache) .. "</cachedir>",
      }
      if include_sys_fonts then
        fc[#fc + 1] = '  <include ignore_missing="yes">/opt/homebrew/etc/fonts/fonts.conf</include>'
        fc[#fc + 1] = '  <include ignore_missing="yes">/usr/local/etc/fonts/fonts.conf</include>'
        fc[#fc + 1] = '  <include ignore_missing="yes">/etc/fonts/fonts.conf</include>'
      end
      fc[#fc + 1] = "  <dir>" .. xml_escape(pfb_dir) .. "</dir>"
      for ps, lpath in vim.spairs(ps_to_link) do
        fc[#fc + 1] = '  <match target="pattern">'
        fc[#fc + 1] = '    <test name="family" compare="eq"><string>' .. xml_escape(ps) .. "</string></test>"
        fc[#fc + 1] = '    <edit name="file" mode="assign" binding="strong"><string>' .. xml_escape(lpath) .. "</string></edit>"
        fc[#fc + 1] = "  </match>"
      end
      fc[#fc + 1] = "</fontconfig>\n"
      local fc_content = table.concat(fc, "\n")
      fonts_conf = map_dir .. "/fonts.conf"
      fonts_conf_hash = vim.fn.sha256(fc_content)
      if read_file(fonts_conf) ~= fc_content then
        write_file(fonts_conf, fc_content)
      end
      noemb_dir = ndir
    end
  end

  return map_dir, noemb_dir, fonts_conf, fonts_conf_hash
end

function F.has_font_map_miss(stdout)
  if not stdout then return false end
  return stdout:find("mktexpk", 1, true) ~= nil
    or stdout:find(".pk>", 1, true) ~= nil
    or stdout:find("not found in font map", 1, true) ~= nil
    or stdout:find("cannot open font map", 1, true) ~= nil
    or stdout:find("builtin glyph names is empty", 1, true) ~= nil
end

function F.has_missing_file_err(stdout)
  if not stdout then return false end
  return stdout:find("I can't find file", 1, true) ~= nil
    or stdout:find("!pdfTeX error:", 1, true) ~= nil -- fatal, e.g. a font file outside the known directories
    or stdout:find("not found.", 1, true) ~= nil
    or stdout:find("Font ", 1, true) ~= nil and stdout:find("not loadable", 1, true) ~= nil
end

-- LaTeX replaces a font silently when it cannot find its .fd file.
function F.has_undefined_shape(stdout)
  return stdout ~= nil and stdout:find("LaTeX Font Warning: Font shape [^\n]- undefined") ~= nil
end

-- Extract system TeX Live directories from a -recorder .fls file (excluding build/project dirs).
function F.extract_tex_dirs(fls_text, build_dir, root_dir, pfb_paths, into)
  local dirs = into or {}
  local added = false
  local function add_dir(d)
    if not d or d == "" then return end
    if d:sub(1, #build_dir) == build_dir or d:sub(1, #root_dir) == root_dir then return end
    if not dirs[d] and uv.fs_stat(d) then dirs[d] = true; added = true end
  end
  if fls_text then
    for path in fls_text:gmatch("INPUT (/[^\r\n]+)") do
      add_dir(vim.fs.dirname(path))
    end
  end
  for _, abs in pairs(pfb_paths or {}) do
    add_dir(vim.fs.dirname(abs))
  end
  if stock_map_path then
    add_dir(vim.fs.dirname(stock_map_path))
  end
  -- Include standard sibling math/base directories so math preloading ($x$) on
  -- prose-only documents (e.g. with \usepackage{amsmath}) never misses cmex7/symbols.
  local roots = {}
  for d in pairs(dirs) do
    local dist = d:match("^(.+/texmf%-dist)/")
    if dist then roots[dist] = true end
  end
  for dist in pairs(roots) do
    add_dir(dist .. "/fonts/tfm/public/cm")
    add_dir(dist .. "/fonts/tfm/public/amsfonts/cmextra")
    add_dir(dist .. "/fonts/tfm/public/amsfonts/symbols")
    add_dir(dist .. "/fonts/type1/public/amsfonts/cm")
    add_dir(dist .. "/fonts/type1/public/amsfonts/cmextra")
    add_dir(dist .. "/fonts/type1/public/amsfonts/symbols")
    add_dir(dist .. "/tex/latex/base")
  end
  return dirs, added
end

-- Create an empty ls-R directory so kpathsea skips parsing the 4.7 MB texmf-dist/ls-R.
function F.ensure_empty_dbs(dir)
  local edb = dir .. "/emptydb"
  local lsr = edb .. "/ls-R"
  if not uv.fs_stat(lsr) then
    write_file(lsr, "% ls-R\n")
  end
  return edb
end

-- Parse LP_TIKZ:<idx>:<wd_sp>:<ht_sp>:<dp_sp> lines emitted by the full build's tikzpicture hook.
function F.parse_tikz_boxes(stdout)
  local boxes = {}
  if not stdout then return boxes end
  for idx_s, wd, ht, dp in stdout:gmatch("LP_TIKZ:(%d+):(%-?%d+):(%-?%d+):(%-?%d+)") do
    boxes[tonumber(idx_s)] = { wd = tonumber(wd), ht = tonumber(ht), dp = tonumber(dp) }
  end
  return boxes
end

-- Replace safe top-level tikzpicture blocks in prefix_text (before any \input/\include)
-- with exact-sized invisible boxes so warmup skips PGF math while preserving exact page breaks.
function F.replace_prefix_tikz(prefix_text, tikz_boxes)
  if not prefix_text or prefix_text == "" or not tikz_boxes or not next(tikz_boxes) then
    return prefix_text
  end
  -- Only substitute up to the first \input/\include so sequential indices match 1-to-1.
  local stop_at = #prefix_text + 1
  local lines = F.split_lines(prefix_text)
  local offset = 1
  for _, raw in ipairs(lines) do
    local code = strip_line(raw)
    if code:find("\\input%s*{") or code:find("\\include%s*{") then
      stop_at = offset
      break
    end
    offset = offset + #raw + 1
  end

  local head = prefix_text:sub(1, stop_at - 1)
  local tail = prefix_text:sub(stop_at)
  local out = {}
  local pos = 1
  local idx = 0

  while true do
    local s, e = head:find("\\begin%s*{%s*tikzpicture%s*}", pos)
    if not s then
      out[#out + 1] = head:sub(pos)
      break
    end
    local es, ee = head:find("\\end%s*{%s*tikzpicture%s*}", e + 1)
    if not es then
      out[#out + 1] = head:sub(pos)
      break
    end
    idx = idx + 1
    local body = head:sub(e + 1, es - 1)
    local box = tikz_boxes[idx]
    -- Check for constructs that have global side effects or nested tikzpictures.
    local unsafe = body:find("\\begin%s*{%s*tikzpicture%s*}")
      or body:find("remember%s+picture")
      or body:find("overlay")
      or body:find("\\label%s*{")
      or body:find("\\refstepcounter")
      or body:find("\\caption")
      or body:find("\\footnote")
      or body:find("\\gdef")
      or body:find("\\xdef")
      or body:find("\\global")
    out[#out + 1] = head:sub(pos, s - 1)
    if box and not unsafe and box.wd >= 0 and box.ht >= 0 and box.dp >= 0 then
      out[#out + 1] = ("\\leavevmode\\hbox to %dsp{\\vrule width 0pt height %dsp depth %dsp\\hss}")
        :format(box.wd, box.ht, box.dp)
    else
      out[#out + 1] = head:sub(s, ee)
    end
    pos = ee + 1
  end

  return table.concat(out) .. tail
end

-- Cross-restart cache manifest (persists .fmt metadata, fonts, pfb paths, and tex dirs).
function F.load_cache(dir)
  local raw = read_file(dir .. "/lp_cache.json")
  if not raw then return nil end
  local ok, data = pcall(vim.json.decode, raw)
  return ok and type(data) == "table" and data or nil
end

function F.save_cache(dir, data)
  local ok, encoded = pcall(vim.json.encode, data)
  if ok and encoded then
    pcall(write_file, dir .. "/lp_cache.json", encoded)
  end
end

-- Copy auxiliary/bib files from src_dir to dst_dir so a worker reads identical state.
local COPY_EXTS = {
  aux = true, toc = true, lof = true, lot = true, out = true,
  nav = true, snm = true, bcf = true, bbl = true, blg = true,
}

function F.copy_state_files(src_dir, dst_dir, subdirs)
  vim.fn.mkdir(dst_dir, "p")
  for _, sub in ipairs(subdirs or {}) do
    vim.fn.mkdir(dst_dir .. "/" .. sub, "p")
  end
  for name in vim.fs.dir(src_dir, { depth = 4, skip = function(d) return not d:match("^w%d+$") and d ~= "fontmap" and d ~= "body" end }) do
    local ext = name:match("%.(%w+)$")
    if ext and COPY_EXTS[ext] or name:match("%.run%.xml$") then
      local sp = src_dir .. "/" .. name
      local dp = dst_dir .. "/" .. name
      vim.fn.mkdir(vim.fs.dirname(dp), "p")
      uv.fs_copyfile(sp, dp)
    end
  end
end

-- Quote path for TeX \input{"..."} (works with and without spaces on TeX Live).
function F.tex_input_cmd(path)
  return '\\input{"' .. path .. '"}'
end

-- Build the TeX init command line for a warm worker (pdflatex or lualatex).
local function build_init_cmd(engine, preamble_path, pref_path, nofiles, fast_end)
  local is_lua = (engine == "lualatex")
  local page_dims = is_lua and [[\the\pagewidth:\the\pageheight]] or [[\the\pdfpagewidth:\the\pdfpageheight]]
  local comp_cmd = is_lua and [[\pdfvariable compresslevel=0\pdfvariable objcompresslevel=0]]
    or [[\pdfcompresslevel=0\pdfobjcompresslevel=0]]

  local parts = {}
  if is_lua and preamble_path then
    parts[#parts + 1] = F.tex_input_cmd(preamble_path)
  end
  parts[#parts + 1] = [[\makeatletter\let\lpend\@@end\makeatother]]
  parts[#parts + 1] = [[\newcount\lppage\lppage=0\relax]]
  parts[#parts + 1] = [[\newcount\lpkeep\lpkeep=1\relax]]
  parts[#parts + 1] = [[\newcount\lpkeepprev\lpkeepprev=0\relax]]
  parts[#parts + 1] = [[\newcount\lpstop\lpstop=999999\relax]]
  parts[#parts + 1] = [[\newif\iflpwarm\lpwarmtrue]]
  parts[#parts + 1] = [[\newif\iflpdone\lpdonefalse]]
  parts[#parts + 1] = [[\AddToHook{shipout/before}{\global\advance\lppage by 1\relax\iflpwarm\DiscardShipoutBox\else\ifnum\lppage<\lpkeep\DiscardShipoutBox\ifnum\lppage=\lpkeepprev\global\synctex=1\relax\fi\else\ifnum\lppage>\lpstop\DiscardShipoutBox\else\typeout{LP_PAGE:\the\lppage:]]
    .. page_dims
    .. [[}\ifnum\lppage<\lpstop\else\global\lpdonetrue\fi\fi\fi\fi}]]
  parts[#parts + 1] = [[\AddToHook{para/begin}{\iflpdone\ifnum\currentgrouplevel=0 \expandafter\expandafter\expandafter\lpend\fi\fi}]]
  if nofiles then parts[#parts + 1] = [[\nofiles]] end
  parts[#parts + 1] = comp_cmd .. [[\synctex=0\relax]]
  parts[#parts + 1] = is_lua and [[\begin{document}]] or [[\begin{document}\pdfmapline{+}]]
  if fast_end then
    -- Short-circuit \enddocument's .aux re-read & rerunfilecheck once all pages ship out.
    parts[#parts + 1] = [[\AddToHook{enddocument/afterlastpage}{\lpend}]]
  end
  if pref_path then
    parts[#parts + 1] = F.tex_input_cmd(pref_path)
  else
    parts[#parts + 1] = is_lua and [[\begingroup\setbox0=\hbox{x $x$}\endgroup]]
      or [[\begingroup\setbox0=\hbox{$x$ \textbf{x} {\large x}{\Large x}{\LARGE x}}\endgroup]]
  end
  parts[#parts + 1] = [[\typeout{LP_WARM_READY:\the\lppage}]]
  return table.concat(parts)
end

-- Worker object: wraps one persistent pdflatex/lualatex process paused on stdin.
local Worker = {}
Worker.__index = Worker

function F.spawn_worker(spec)
  local engine = spec.engine or "pdflatex"
  local w = setmetatable({
    id = spec.id,
    engine = engine,
    wdir = spec.wdir,
    job = spec.job,
    fmt_hash = spec.fmt_hash,
    aux_hash = spec.aux_hash,
    split_line = spec.split_line,
    sub_file = spec.sub_file,
    sub_split = spec.sub_split or 1,
    ckpt_key = spec.ckpt_key,
    prefix_hash = spec.prefix_hash,
    overlay_seq = spec.overlay_seq,
    nofiles = spec.nofiles,
    noemb = spec.noemb,
    fast_end = spec.fast_end,
    state = "warming",
    shipped_in_prefix = 0,
    started_at = uv.hrtime(),
    warm_buf = "",
    hot_chunks = {},
    ready_waiters = {},
    on_state_change = spec.on_state_change,
    timeout = spec.timeout or 60000,
    exited = false,
    stdout_eof = false,
    stderr_eof = false,
    finished = false,
  }, Worker)

  F.copy_state_files(spec.src_dir, spec.wdir, spec.subdirs)

  local preamble_path = nil
  if engine == "lualatex" and spec.preamble_text then
    preamble_path = spec.wdir .. "/lp_preamble.tex"
    write_file(preamble_path, spec.preamble_text)
  end

  local pref_path = nil
  if spec.sub_prefix_text and spec.sub_prefix_text ~= "" then
    local sub_pref_path = spec.wdir .. "/lp_sub_prefix.tex"
    write_file(sub_pref_path, spec.sub_prefix_text)
    pref_path = spec.wdir .. "/lp_prefix.tex"
    write_file(pref_path, (spec.prefix_text or "") .. F.tex_input_cmd(sub_pref_path) .. "\n")
  elseif spec.prefix_text and spec.prefix_text ~= "" then
    pref_path = spec.wdir .. "/lp_prefix.tex"
    write_file(pref_path, spec.prefix_text)
  end

  local init = build_init_cmd(engine, preamble_path, pref_path, spec.nofiles, spec.fast_end)
  local args = {
    "-interaction=errorstopmode",
    "-halt-on-error",
    "-file-line-error",
    "-synctex=-1",
  }
  if engine == "pdflatex" and spec.fmt_arg then
    args[#args + 1] = "-fmt=" .. spec.fmt_arg
  elseif engine == "pdflatex" and spec.fmt_path then
    args[#args + 1] = "-fmt=" .. spec.fmt_path
  end
  args[#args + 1] = "-output-directory=" .. spec.wdir
  args[#args + 1] = "-jobname=" .. spec.job
  if spec.shell_escape then args[#args + 1] = "-shell-escape" end
  args[#args + 1] = init

  local stdin = assert(uv.new_pipe(false))
  local stdout = assert(uv.new_pipe(false))
  local stderr = assert(uv.new_pipe(false))
  w.stdin, w.stdout, w.stderr = stdin, stdout, stderr

  local exe = vim.fn.exepath(engine)
  if exe == "" then exe = engine end

  local proc, pid = uv.spawn(exe, {
    args = args,
    cwd = spec.root,
    env = build_env(spec.env),
    stdio = { stdin, stdout, stderr },
  }, vim.schedule_wrap(function(code, signal)
    w:_on_exit(code, signal)
  end))

  if not proc then
    close_handle(stdin); close_handle(stdout); close_handle(stderr)
    w.state = "dead"
    w.warm_failed = true
    return w
  end

  w.proc, w.pid = proc, pid
  w.timer = uv.new_timer()
  w.timer:start(math.min(w.timeout, 15000), 0, vim.schedule_wrap(function()
    if w.state == "warming" then
      w.warm_failed = true
      w:kill()
    end
  end))

  stdout:read_start(vim.schedule_wrap(function(err, chunk)
    if err or not chunk then
      w.stdout_eof = true
      close_handle(w.stdout)
      w:_maybe_finish()
      return
    end
    if w.state == "warming" then
      w.warm_buf = w.warm_buf .. chunk
      local n = w.warm_buf:match("LP_WARM_READY:(%d+)\r?\n")
      if n then
        w.shipped_in_prefix = tonumber(n) or 0
        w.state = "ready"
        w.ready_at = uv.hrtime()
        if w.timer and not w.timer:is_closing() then w.timer:stop() end
        local waiters = w.ready_waiters
        w.ready_waiters = {}
        for _, cb in ipairs(waiters) do cb(true) end
        if w.on_state_change then w.on_state_change(w) end
      end
    elseif w.state == "running" then
      w.hot_chunks[#w.hot_chunks + 1] = chunk
    end
  end))

  stderr:read_start(vim.schedule_wrap(function(err, chunk)
    if err or not chunk then
      w.stderr_eof = true
      close_handle(w.stderr)
      w:_maybe_finish()
      return
    end
    if w.state == "running" then
      w.err_chunks = w.err_chunks or {}
      w.err_chunks[#w.err_chunks + 1] = chunk
    end
  end))

  return w
end

function Worker:_on_exit(code, signal)
  self.exited = true
  self.exit_code = code
  self.exit_signal = signal
  close_handle(self.proc)
  self:_maybe_finish()
end

function Worker:_maybe_finish()
  if self.finished then return end
  if not self.exited then return end
  if not self.killed and not (self.stdout_eof and self.stderr_eof) then return end
  self.finished = true

  if self.timer then
    if not self.timer:is_closing() then self.timer:stop(); self.timer:close() end
    self.timer = nil
  end
  close_handle(self.stdin)
  close_handle(self.stdout)
  close_handle(self.stderr)
  close_handle(self.proc)

  local prev_state = self.state
  if prev_state == "warming" then
    self.warm_failed = true
  end
  self.state = "dead"

  local waiters = self.ready_waiters
  self.ready_waiters = {}
  for _, cb in ipairs(waiters) do cb(false) end

  if self.done_cb then
    local cb = self.done_cb
    self.done_cb = nil
    cb({
      code = self.timed_out and 124 or (self.killed and -1 or (self.exit_code or 1)),
      signal = self.exit_signal,
      killed = self.killed,
      stdout = table.concat(self.hot_chunks),
      stderr = self.err_chunks and table.concat(self.err_chunks) or "",
      warm_stdout = self.warm_buf,
    })
  end
  if self.on_state_change then self.on_state_change(self, prev_state) end
end

function Worker:wait_ready(cb)
  if self.state == "ready" then return cb(true) end
  if self.state ~= "warming" then return cb(false) end
  self.ready_waiters[#self.ready_waiters + 1] = cb
end

-- Wake a ready worker with the suffix file and keep/stop bounds.
function Worker:run_suffix(suffix_path, keep_from, stop_page, timeout, cb)
  if self.state ~= "ready" then
    return cb({ code = -1, stdout = "", stderr = "worker not ready" })
  end
  self.state = "running"
  self.done_cb = cb
  self.hot_chunks = {}
  self.err_chunks = nil

  if self.timer and not self.timer:is_closing() then
    self.timer:start(timeout or self.timeout, 0, vim.schedule_wrap(function()
      if self.state == "running" then
        self.timed_out = true
        self:kill()
      end
    end))
  end

  -- Enable SyncTeX 1 page before keep_from so TeX's page-break lookahead into the
  -- top of page keep_from always carries valid SyncTeX records.
  local synctex_now = (keep_from <= self.shipped_in_prefix + 2) and "\\synctex=1\\relax" or "\\synctex=0\\relax"
  local cmd = ("\\nonstopmode\\lpwarmfalse\\lpkeep=%d\\relax\\lpkeepprev=%d\\relax\\lpstop=%d\\relax%s%s\n")
    :format(keep_from, math.max(0, keep_from - 2), stop_page, synctex_now, F.tex_input_cmd(suffix_path))

  if self.stdin and not self.stdin:is_closing() then
    local stdin = self.stdin
    stdin:write(cmd)
    stdin:shutdown(function() close_handle(stdin) end)
  else
    self:kill()
  end
end

function Worker:kill()
  if self.state == "dead" then return end
  self.killed = true
  self.state = "dead"
  if self.timer then
    if not self.timer:is_closing() then self.timer:stop(); self.timer:close() end
    self.timer = nil
  end
  close_handle(self.stdin)
  close_handle(self.stdout)
  close_handle(self.stderr)
  if self.proc and not self.proc:is_closing() then
    pcall(self.proc.kill, self.proc, "sigkill")
  end
  if self.pid then
    pcall(uv.kill, self.pid, "sigkill")
  end

  local waiters = self.ready_waiters
  self.ready_waiters = {}
  for _, cb in ipairs(waiters) do cb(false) end

  if self.done_cb then
    local cb = self.done_cb
    self.done_cb = nil
    vim.schedule(function()
      cb({ code = self.timed_out and 124 or -1, killed = true, stdout = table.concat(self.hot_chunks), stderr = "" })
    end)
  end
end

-- Clean up a worker's isolated temp directory.
function F.remove_dir(path)
  if path and path ~= "" then
    pcall(vim.fn.delete, path, "rf")
  end
end

return F
