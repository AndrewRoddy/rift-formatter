-- rift-formatter: conform.nvim for rift. Formats files when you save them,
-- using formatters like prettier.
--
-- rift can't send a buffer to a program's stdin, so this formats the file
-- that was just saved instead. The formatter prints the formatted file, the
-- lines that changed get swapped into the buffer, and it's saved again.
local M = {
  name = "rift-formatter",
  version = "0.2.1",
  api_level = 1,
  options = {
    format_on_save = { type = "boolean", default = true, desc = "Format files when they're saved" },
    -- Formatters for each filetype. The first one that's set up is used.
    formatters_by_ft = {
      type = "table",
      merge = "deep",
      default = {
        javascript = { "prettier" },
        typescript = { "prettier" },
        json = { "prettier" },
        cs = { "csharpier" },
        rust = { "rustfmt" },
      },
      desc = "filetype -> list of formatter names",
    },
    formatters = {
      type = "table",
      merge = "deep",
      default = {
        prettier = {
          -- I install prettier with bun, which only makes a prettier.exe.
          command = "prettier",
          -- $FILENAME becomes the file's path. prettier prints the result.
          args = { "$FILENAME" },
        },
        csharpier = {
          -- `dotnet tool install -g csharpier` (CSharpier 1.x).
          command = "csharpier",
          args = { "format", "--write-stdout", "$FILENAME" },
        },
        rustfmt = {
          command = "rustfmt",
          -- Run on its own, rustfmt assumes the 2015 edition, so $RUST_EDITION
          -- comes from the nearest Cargo.toml. skip_children stops it from
          -- formatting the files `mod foo;` points to as well.
          args = { "--edition", "$RUST_EDITION", "--config", "skip_children=true",
                   "--emit", "stdout", "$FILENAME" },
          -- --emit stdout prints a "<path>:" line and a blank line first.
          strip_header = true,
        },
      },
      desc = "name -> { command, args, strip_header } ($FILENAME becomes the file's path, $RUST_EDITION the crate's edition)",
    },
    -- The filetype for each extension, named like Neovim names them. In
    -- Neovim .jsx is javascriptreact, so it isn't formatted unless you add it.
    filetypes = {
      type = "table",
      merge = "deep",
      default = {
        js = "javascript", mjs = "javascript", cjs = "javascript",
        ts = "typescript", mts = "typescript", cts = "typescript",
        json = "json",
        cs = "cs",
        rs = "rust",
      },
      desc = "file extension -> filetype",
    },
  },
}

local is_windows = package.config:sub(1, 1) == "\\"

local opts

local on_done           -- defined below run()
local resave = {}        -- buffers we're saving again after formatting
local last_error = {}    -- the last error from each formatter

local function filetype_of(path)
  local ext = path and path:match("%.([^.\\/]+)$")
  return ext and opts.filetypes[ext:lower()]
end

local function file_exists(path)
  return rift.fs.exists(path)
end

-- Looks for `name` on PATH. On Windows it also tries .exe, .cmd and .bat,
-- and bun's and cargo's bin folders, since rift might not get the same
-- PATH Neovim does.
local function find_executable(name)
  if name:find("[/\\]") then return file_exists(name) and name or nil end
  local dirs = {}
  if is_windows then
    local home = rift.env.get("USERPROFILE")
    if home then
      dirs[#dirs + 1] = home .. "\\.bun\\bin"
      dirs[#dirs + 1] = home .. "\\.cargo\\bin"
    end
  end
  for dir in (rift.env.get("PATH") or ""):gmatch(is_windows and "[^;]+" or "[^:]+") do
    dirs[#dirs + 1] = dir
  end
  local exts = is_windows and { ".exe", ".cmd", ".bat", "" } or { "" }
  for _, dir in ipairs(dirs) do
    for _, ext in ipairs(exts) do
      local candidate = dir .. (is_windows and "\\" or "/") .. name .. ext
      if file_exists(candidate) then return candidate end
    end
  end
  return nil
end

local function resolve_command(name)
  local cfg = opts.formatters[name]
  return cfg and find_executable(cfg.command)
end

local function formatter_for(path)
  local ft = filetype_of(path)
  if not ft then return nil end
  for _, name in ipairs(opts.formatters_by_ft[ft] or {}) do
    if opts.formatters[name] then return name end
  end
  return nil
end

-- The edition from the nearest Cargo.toml that sets one (a workspace member
-- with `edition.workspace = true` gets it from the workspace's). Files
-- outside a crate get the newest edition.
local function rust_edition(path)
  local dir = rift.fs.dirname(path)
  while dir and dir ~= "" do
    local toml = rift.fs.joinpath(dir, "Cargo.toml")
    if file_exists(toml) then
      for line in ((rift.fs.read(toml)) or ""):gmatch("[^\r\n]+") do
        local ed = line:match('^%s*edition%s*=%s*"(%d+)"')
        if ed then return ed end
      end
    end
    local parent = rift.fs.dirname(dir)
    if not parent or parent == dir then break end
    dir = parent
  end
  return "2024"
end

local function run(buf, path, name)
  -- rift-fold takes the lines of closed folds out of the buffer. The
  -- formatter's output still has them, so they'd end up in there twice.
  local ok, fold = pcall(rift.plugin.require, "rift-fold")
  if ok and type(fold) == "table" and fold.has_folds and fold.has_folds(buf) then
    rift.notify("conform: not formatting while folds are closed (zR opens them)", "warn")
    return
  end
  local cfg = opts.formatters[name]
  local cmd = resolve_command(name)
  if not cmd then
    last_error[name] = "'" .. cfg.command .. "' was not found on PATH"
    rift.notify("conform: " .. last_error[name], "warn")
    return
  end
  local args, edition = {}, nil
  for i, a in ipairs(cfg.args or { "$FILENAME" }) do
    if a:find("$RUST_EDITION", 1, true) then
      edition = edition or rust_edition(path)
      a = a:gsub("%$RUST_EDITION", edition)
    end
    args[i] = (a:gsub("%$FILENAME", function() return path end))
  end

  local job = { buf = buf, path = path, formatter = name, stdout = {}, stderr = {},
                strip_header = cfg.strip_header }
  local function collect(into)
    return function(lines)
      for _, line in ipairs(lines) do into[#into + 1] = line end
    end
  end
  local handle = rift.job.start({
    cmd = cmd,
    args = args,
    on_stdout = collect(job.stdout),
    on_stderr = collect(job.stderr),
    on_exit = function(code) on_done(job, code == 0) end,
  })
  -- Formatters here read the file, not stdin.
  handle:close_stdin()
end

local function split_lines(text)
  local lines = {}
  for line in (text .. "\n"):gmatch("(.-)\r?\n") do lines[#lines + 1] = line end
  return lines
end

local function trim_trailing_blank(lines)
  local n = #lines
  while n > 0 and lines[n] == "" do n = n - 1 end
  return n
end

-- Only replaces the lines that changed, so undo, the cursor and the rest of
-- the buffer are left alone as much as possible. Returns true if anything
-- changed.
local function apply_diff(new)
  local buf = rift.buf()
  local old = buf:lines()
  local n, m = trim_trailing_blank(old), trim_trailing_blank(new)
  -- Never turn a non-empty buffer into an empty one.
  if n == 0 or m == 0 then return false end

  local p = 0
  while p < n and p < m and old[p + 1] == new[p + 1] do p = p + 1 end
  if p == n and p == m then return false end
  local q = 0
  while q < n - p and q < m - p and old[n - q] == new[m - q] do q = q + 1 end

  local s, e = p + 1, n - q
  local ns, ne = p + 1, m - q
  -- If lines were only added, there's nothing to replace, so include one
  -- line that didn't change.
  if s > e then
    if p > 0 then
      s, ns = p, p
    else
      e, ne = 1, ne + 1
    end
    e = math.max(e, s)
  end

  local slice = {}
  for i = ns, ne do slice[#slice + 1] = new[i] end

  local win = rift.win()
  local cur = win:cursor()
  local row, col = cur.row, cur.col
  buf:set_lines(s, e, slice)
  if row > e then row = row + #slice - (e - s + 1) end
  row = math.max(1, math.min(row, buf:info().line_count))
  col = math.max(0, math.min(col, #buf:line(row) - 1))
  win:set_cursor({ row = row, col = col })
  return true
end

function on_done(job, success)
  if not success then
    local output = table.concat(job.stderr, "\n")
    if #job.stdout > 0 then
      output = output .. (output ~= "" and "\n" or "") .. table.concat(job.stdout, "\n")
    end
    local msg = output:match("[^\r\n]+") or "exited with an error"
    last_error[job.formatter] = output
    rift.notify("conform: " .. job.formatter .. " failed: " .. msg, "warn")
    return
  end
  last_error[job.formatter] = nil

  -- Leave the buffer alone if you've switched away or typed since saving,
  -- because the formatted text would be out of date.
  local cur = rift.buf()
  if cur.id ~= job.buf.id or cur:info().dirty then return end
  -- Only stdout, so stderr never ends up in the file. Just in case a
  -- formatter prints warnings to stdout too, drop those.
  local lines = job.stdout
  while #lines > 0 and lines[#lines]:match("^%[warn%]") do lines[#lines] = nil end
  if job.strip_header then
    local suffix = rift.fs.basename(job.path) .. ":"
    if lines[1] and lines[1]:sub(-#suffix) == suffix and lines[2] == "" then
      table.remove(lines, 1)
      table.remove(lines, 1)
    end
  end
  -- A formatter can exit 0 and print nothing, e.g. CSharpier on a file it
  -- skips (*.g.cs, .csharpierignore). That isn't "the file is now empty",
  -- and applying it would wipe the buffer, so leave the buffer alone.
  if trim_trailing_blank(lines) == 0 then
    if trim_trailing_blank(cur:lines()) > 0 then
      last_error[job.formatter] = "printed nothing, so the buffer was left alone"
      rift.notify("conform: " .. job.formatter .. " printed nothing; buffer left unchanged", "warn")
    end
    return
  end
  if apply_diff(lines) then
    resave[job.buf.id] = true
    cur:save()
  end
end

function M.format(buf, path)
  buf = buf or rift.buf()
  path = path or buf:info().path
  local name = formatter_for(path)
  if not name then
    rift.notify("conform: no formatter for " .. (path and rift.fs.basename(path) or "this buffer"), "warn")
    return
  end
  if buf:info().dirty then
    -- The formatter reads the file on disk, so save first. Saving formats
    -- it anyway.
    buf:save()
    return
  end
  run(buf, path, name)
end

local function info()
  local path = rift.buf():info().path
  local ft = filetype_of(path)
  local lines = {
    "File:       " .. (path or "(none)"),
    "Filetype:   " .. (ft or "(no formatter mapping)"),
    "On save:    " .. tostring(opts.format_on_save),
    "",
    "Formatters:",
  }
  local names = {}
  for name in pairs(opts.formatters) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local fts = {}
    for f, list in pairs(opts.formatters_by_ft) do
      for _, n in ipairs(list) do
        if n == name then fts[#fts + 1] = f end
      end
    end
    table.sort(fts)
    lines[#lines + 1] = string.format("  %s  ->  %s", name,
      resolve_command(name) or (opts.formatters[name].command .. " (not found)"))
    lines[#lines + 1] = "    filetypes: " .. table.concat(fts, ", ")
    if last_error[name] then
      lines[#lines + 1] = "    last error:"
      for _, l in ipairs(split_lines(last_error[name])) do
        lines[#lines + 1] = "      " .. l
      end
    end
  end
  rift.ui.float({ title = "ConformInfo", lines = lines })
end

function M.setup(o)
  opts = o

  rift.cmd.register("Format", function() M.format() end, { desc = "Format the buffer with its formatter" })
  rift.cmd.register("ConformInfo", info, { desc = "Show formatter configuration" })

  rift.event.on("BufSavePost", function(ev)
    if resave[ev.buf.id] then
      resave[ev.buf.id] = nil
      return
    end
    if opts.format_on_save and formatter_for(ev.path) then
      run(ev.buf, ev.path, formatter_for(ev.path))
    end
  end)

end

M._apply_diff = apply_diff

return M
