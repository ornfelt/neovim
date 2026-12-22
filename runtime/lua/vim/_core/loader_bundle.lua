--- The startup bundle of |vim.loader|: the compiled chunks of all the Lua files Nvim loads, in one
--- file. Not upstream, see |vim.loader.bundle()|.
---
--- vim.loader keeps a cache file per module, so a config with 300 modules opens 300 files at every
--- start. That costs little on Linux and most of the startup time on Windows, where each open goes
--- through the filter drivers (Defender). With the bundle a start opens one file; each source file is
--- still checked by its size and mtime, so an edited file is picked up at once.
---
--- It also remembers where programs were found: a config that looks for 20 language servers with
--- |exepath()| searches $PATH for tens of milliseconds. The results are used only while Nvim starts,
--- and only if no directory in $PATH has changed since (a new or removed file changes its mtime).
---
--- File: "<VERSION>,<Lua version>,<index size>,<chunks size>\0" .. index (mpack) .. chunks.
--- Index: { files = path -> { size, mtime sec, mtime nsec, offset, length },
---          path_state = see path_state(), exes = see os_exe_cache() }.
local uv = vim.uv

local VERSION = 2
local LUA_VERSION = jit and jit.version or _VERSION
local FILE_NAME = 'start.bundle'
-- After startup: the config's own deferred work has loaded its modules by then.
local SAVE_DELAY_MS = 1000

local M = {}

--- @class vim.loader.BundleEntry
--- @field [1] integer size of the source file
--- @field [2] integer mtime sec
--- @field [3] integer mtime nsec
--- @field [4] integer? offset in `chunks`
--- @field [5] integer? length in `chunks`
--- @field chunk string? not in the file yet

local path --- @type string
local entries = {} --- @type table<string, vim.loader.BundleEntry>
local chunks = '' --- @type string
local checked = {} --- @type table<string, true> entries known to match their source
local dirty = false
local path_state --- @type string what `exes` depends on
local exes = '' --- @type string results of $PATH searches

--- @return string changes when a search of $PATH may give another result
local function get_path_state()
  local path = vim.env.PATH or ''
  local parts = { path, vim.env.PATHEXT or '' }
  for dir in vim.gsplit(path, vim.fn.has('win32') == 1 and ';' or ':', { plain = true }) do
    local stat = uv.fs_stat(dir)
    parts[#parts + 1] = stat and ('%d.%d'):format(stat.mtime.sec, stat.mtime.nsec) or '-'
  end
  return table.concat(parts, '\n')
end

--- @param e vim.loader.BundleEntry
--- @param stat vim.loader.CacheHash
local function is_current(e, stat)
  return e[1] == stat.size and e[2] == stat.mtime.sec and e[3] == stat.mtime.nsec
end

--- @param e vim.loader.BundleEntry
--- @return string
local function chunk_of(e)
  return e.chunk or chunks:sub(e[4] + 1, e[4] + e[5])
end

local function read()
  local f = uv.fs_open(path, 'r', 438)
  if not f then
    return
  end
  local data = uv.fs_read(f, assert(uv.fs_fstat(f)).size, 0) or ''
  uv.fs_close(f)

  local head_end = data:find('\0', 1, true)
  local head = head_end and vim.split(data:sub(1, head_end - 1), ',', { plain = true }) or {}
  local index_len, chunks_len = tonumber(head[3]), tonumber(head[4])
  if
    head[1] ~= tostring(VERSION)
    or head[2] ~= LUA_VERSION
    or not (index_len and chunks_len)
    or #data ~= head_end + index_len + chunks_len
  then
    return -- Written by another Nvim, or damaged: this start writes a new one.
  end
  local ok, index = pcall(vim.mpack.decode, data:sub(head_end + 1, head_end + index_len))
  if ok and type(index) == 'table' then
    entries = index.files
    if index.path_state == path_state then
      exes = index.exes
    end
    chunks = data:sub(head_end + index_len + 1)
  end
end

--- Writes the bundle, if this Nvim loaded something that is not in it.
function M.save()
  -- From now on $PATH is searched as usual.
  local found = vim._exe_cache()
  if found and found ~= exes then
    exes = found
    dirty = true
  end
  if not dirty then
    return
  end
  dirty = false

  local index = {} --- @type table<string, vim.loader.BundleEntry>
  local parts = {} --- @type string[]
  local offset = 0
  for name, e in pairs(entries) do
    -- What this session did not load may be gone (a removed plugin) or changed.
    local stat = not checked[name] and uv.fs_stat(name)
    if checked[name] or (stat and is_current(e, stat)) then
      local chunk = chunk_of(e)
      index[name] = { e[1], e[2], e[3], offset, #chunk }
      parts[#parts + 1] = chunk
      offset = offset + #chunk
    end
  end
  local packed = vim.mpack.encode({ files = index, path_state = path_state, exes = exes })
  local head = table.concat({ VERSION, LUA_VERSION, #packed, offset }, ',') .. '\0'
  local data = head .. packed .. table.concat(parts)

  -- Renamed into place: another Nvim that starts now reads the old or the new file, never a part.
  local f, tmp = uv.fs_mkstemp(path .. '.XXXXXX')
  if not f then
    return
  end
  local written = uv.fs_write(f, data)
  uv.fs_close(f)
  if written ~= #data or not uv.fs_rename(tmp, path) then
    uv.fs_unlink(tmp)
  end
end

--- @param dir string
function M.start(dir)
  if path then
    return
  end
  path = dir .. '/' .. FILE_NAME
  path_state = get_path_state()
  read()
  vim._exe_cache(exes)

  local group = vim.api.nvim_create_augroup('nvim.loader.bundle', {})
  vim.api.nvim_create_autocmd('VimEnter', {
    group = group,
    once = true,
    callback = function()
      vim.defer_fn(M.save, SAVE_DELAY_MS)
    end,
  })
  -- Modules loaded later, by a key or a filetype.
  vim.api.nvim_create_autocmd('VimLeavePre', { group = group, callback = M.save })
end

--- @param name string normalized path of the source file
--- @param stat vim.loader.CacheHash
--- @param mode? "b"|"t"|"bt"
--- @param env? table
--- @return function? chunk nil: not in the bundle, or out of date
function M.load(name, stat, mode, env)
  local e = entries[name]
  if e and is_current(e, stat) then
    checked[name] = true
    return (load(chunk_of(e), '@' .. name, mode, env))
  end
end

--- @param name string normalized path of the source file
--- @param stat vim.loader.CacheHash
--- @param chunk string bytecode
function M.add(name, stat, chunk)
  entries[name] = { stat.size, stat.mtime.sec, stat.mtime.nsec, chunk = chunk }
  checked[name] = true
  dirty = true
end

return M
