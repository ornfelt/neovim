-- Test suite for testing interactions with API bindings
local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each, setup, teardown, finally =
  t.describe, t.it, t.before_each, t.setup, t.teardown, t.finally
local exec_lua = n.exec_lua
local command = n.command
local clear = n.clear
local eq = t.eq

describe('vim.loader', function()
  before_each(clear)

  it('can be disabled', function()
    exec_lua(function()
      local orig_loader = _G.loadfile
      local orig_loaders = { unpack(package.loaders) }
      vim.loader.enable()
      assert(orig_loader ~= _G.loadfile)
      vim.loader.enable(false)
      assert(orig_loader == _G.loadfile)
      assert(vim.deep_equal(orig_loaders, package.loaders))
    end)
  end)

  it('works with --luamod-dev #27413', function()
    clear({ args = { '--luamod-dev' } })
    exec_lua(function()
      vim.loader.enable()

      require('vim.fs')

      -- try to load other vim submodules as well (Nvim Lua stdlib)
      for key, _ in pairs(vim._submodules) do
        local modname = 'vim.' .. key -- e.g. "vim.fs"

        local lhs = vim[key]
        local rhs = require(modname)
        assert(
          lhs == rhs,
          ('%s != require("%s"), %s != %s'):format(modname, modname, tostring(lhs), tostring(rhs))
        )
      end
    end)
  end)

  it('handles changing files #23027', function()
    exec_lua(function()
      vim.loader.enable()
    end)

    local tmp = t.tmpname()
    command('edit ' .. tmp)

    eq(
      1,
      exec_lua(function()
        vim.api.nvim_buf_set_lines(0, 0, -1, true, { '_G.TEST=1' })
        vim.cmd.write()
        loadfile(tmp)()
        return _G.TEST
      end)
    )

    -- fs latency
    vim.uv.sleep(10)

    eq(
      2,
      exec_lua(function()
        vim.api.nvim_buf_set_lines(0, 0, -1, true, { '_G.TEST=2' })
        vim.cmd.write()
        loadfile(tmp)()
        return _G.TEST
      end)
    )
  end)

  describe('bundle()', function()
    -- Not the user's cache: these tests delete and replace the bundle.
    local cache_env = 'XDG_CACHE_HOME'
    local old_cache = vim.uv.os_getenv(cache_env)
    local cache = vim.fs.normalize(t.tmpname(false))
    setup(function()
      t.mkdir(cache)
      vim.uv.os_setenv(cache_env, cache)
    end)
    teardown(function()
      n.check_close()
      if old_cache then
        vim.uv.os_setenv(cache_env, old_cache)
      else
        vim.uv.os_unsetenv(cache_env)
      end
      n.rmdir(cache)
    end)

    --- Starts Nvim with the bundle on, loads the file and quits, which writes the bundle.
    --- @param file string
    --- @return integer result, integer opened how many cache files of single modules were read
    local function load_in_new_session(file)
      clear()
      local rv = exec_lua(function()
        local opened = 0
        local fs_open = vim.uv.fs_open
        vim.uv.fs_open = function(path, flags, ...)
          if path:find('luac$') and flags == 'r' then
            opened = opened + 1
          end
          return fs_open(path, flags, ...)
        end
        vim.loader.bundle()
        vim.loader.enable()
        return { loadfile(file)(), opened }
      end)
      n.expect_exit(command, 'qall!')
      return unpack(rv)
    end

    local function bundle_path()
      clear()
      return exec_lua('return vim.fn.stdpath("cache") .. "/luac/start.bundle"')
    end

    it('loads from one file, and notices a changed source', function()
      os.remove(bundle_path())
      local tmp = t.tmpname()
      t.write_file(tmp, 'return 1')
      eq({ 1, 1 }, { load_in_new_session(tmp) }) -- looked for a cache file, compiled the source
      eq({ 1, 0 }, { load_in_new_session(tmp) }) -- from the bundle
      t.write_file(tmp, 'return 22')
      eq({ 22, 1 }, { load_in_new_session(tmp) })
      eq({ 22, 0 }, { load_in_new_session(tmp) })
    end)

    it('works when another Nvim creates the cache directory at the same time', function()
      clear()
      eq(
        true,
        exec_lua(function()
          local mkdir = vim.fn.mkdir
          vim.fn.mkdir = function(...)
            vim.fn.mkdir = mkdir
            mkdir(...)
            error('Vim:E739: Cannot create directory: file already exists')
          end
          vim.loader.bundle()
          vim.loader.enable()
          return vim.loader.enabled
        end)
      )
    end)

    it('ignores a damaged file and drops removed sources', function()
      local bundle = bundle_path()
      local tmp, gone = t.tmpname(), t.tmpname()
      t.write_file(tmp, 'return 3')
      t.write_file(gone, 'return 4')
      load_in_new_session(gone)
      eq(true, t.read_file(bundle):find(vim.fs.normalize(gone), 1, true) ~= nil)
      os.remove(gone)
      load_in_new_session(tmp)
      eq(nil, t.read_file(bundle):find(vim.fs.normalize(gone), 1, true))

      local data = t.read_file(bundle)
      for _, damaged in ipairs({ '', 'x', data:sub(1, #data - 1), ('\0'):rep(#data) }) do
        t.write_file(bundle, damaged)
        eq(3, (load_in_new_session(tmp)))
      end
      eq({ 3, 0 }, { load_in_new_session(tmp) })
    end)

    it('remembers where programs are until a directory in $PATH changes', function()
      local is_win = t.is_os('win')
      local program = 'Xprogram' .. (is_win and '.cmd' or '')
      local root = vim.fs.normalize(t.tmpname(false))
      local dir1, dir2, cwd = root .. '/1', root .. '/2', root .. '/cwd'
      for _, dir in ipairs({ root, dir1, dir2, cwd }) do
        t.mkdir(dir)
      end
      finally(function()
        n.rmdir(root)
      end)
      local function add_program(dir)
        t.write_file(dir .. '/' .. program, '')
        vim.uv.fs_chmod(dir .. '/' .. program, 493)
      end

      --- Looks for the program in a new session.
      --- @param path string[]
      --- @return string found directory of the program, '' if it was not found
      --- @return boolean remembered
      local function find(path)
        clear({
          env = { PATH = table.concat(path, is_win and ';' or ':'), [cache_env] = cache },
        })
        local rv = exec_lua(function()
          vim.fn.chdir(cwd)
          vim.loader.bundle()
          local known = vim._exe_cache() or ''
          vim._exe_cache(known)
          local exe = vim.fn.exepath('Xprogram')
          assert(vim.fn.executable('Xprogram') == (exe == '' and 0 or 1))
          return {
            exe == '' and '' or vim.fs.dirname(vim.fs.normalize(exe)),
            known:find('\nXprogram\t', 1, true) ~= nil,
          }
        end)
        n.expect_exit(command, 'qall!')
        return unpack(rv)
      end

      os.remove(bundle_path())
      eq({ '', false }, { find({ dir1, dir2 }) })
      eq({ '', true }, { find({ dir1, dir2 }) })
      add_program(dir2)
      eq({ dir2, false }, { find({ dir1, dir2 }) })
      eq({ dir2, true }, { find({ dir1, dir2 }) })
      add_program(dir1)
      eq({ dir1, false }, { find({ dir1, dir2 }) })
      eq({ dir1, true }, { find({ dir1, dir2 }) })
      eq({ dir2, false }, { find({ dir2, dir1 }) }) -- another $PATH
      eq({ dir2, true }, { find({ dir2, dir1 }) })
      eq({ dir1, true }, { find({ dir1, dir2 }) }) -- the first one is still known
      os.remove(dir2 .. '/' .. program)
      eq({ dir1, false }, { find({ dir2, dir1 }) })

      -- An empty directory in $PATH is the current one: always looked at, never remembered.
      eq({ dir1, false }, { find({ dir2, '', dir1 }) })
      eq({ dir1, true }, { find({ dir2, '', dir1 }) })
      add_program(cwd)
      eq({ cwd, true }, { find({ dir2, '', dir1 }) })
      os.remove(cwd .. '/' .. program)
      eq({ dir1, true }, { find({ dir2, '', dir1 }) })
    end)

    it('ignores a remembered program that is not in $PATH', function()
      local program = 'Xprogram' .. (t.is_os('win') and '.cmd' or '')
      local root = vim.fs.normalize(t.tmpname(false))
      finally(function()
        n.rmdir(root)
      end)
      for _, dir in ipairs({ '', '/1', '/2' }) do
        t.mkdir(root .. dir)
        t.write_file(root .. dir .. '/' .. program, '')
        vim.uv.fs_chmod(root .. dir .. '/' .. program, 493)
      end
      clear({ env = { PATH = root .. '/2', [cache_env] = cache } })
      local exe = exec_lua(function()
        vim._exe_cache(('\nXprogram\t%s\n'):format(root .. '/1/' .. program))
        return vim.fn.exepath('Xprogram')
      end)
      eq(root .. '/2/' .. program, vim.fs.normalize(exe))
    end)

    it('searches $PATH as usual after startup', function()
      clear()
      eq(
        { true, true },
        exec_lua(function()
          vim.loader.bundle()
          require('vim._core.loader_bundle').save()
          local off = vim._exe_cache() == nil
          -- $PATH changed while Nvim starts.
          vim._exe_cache('\nXprogram\t\n')
          vim.env.PATH = vim.fs.dirname(vim.v.progpath)
          vim._exe_cache('\nnvim\t\n')
          vim.env.PATH = vim.env.PATH .. (vim.fn.has('win32') == 1 and ';' or ':')
          return { off, vim.fn.executable('nvim') == 1 }
        end)
      )
    end)
  end)

  it('replaces a stale cache file instead of modifying it', function()
    local root = t.tmpname(false)
    assert(t.mkdir(root))
    t.finally(function()
      n.rmdir(root)
    end)
    clear({ env = { XDG_CACHE_HOME = root } })
    local mod = root .. '/mod.lua'
    local link = root .. '/link'

    local function load_mod(text)
      t.write_file(mod, text)
      return exec_lua(function()
        vim.loader.enable()
        return loadfile(mod)()
      end)
    end

    eq(1, load_mod('return 1'))
    local cached = exec_lua([[return vim.fn.glob(vim.loader.path .. '/*', true, true)]])
    eq(1, #cached)
    -- The link keeps the old file, like another Nvim that is still reading it.
    assert(vim.uv.fs_link(cached[1], link))
    local old = t.read_file(link)

    eq(22, load_mod('return 22'))
    assert(old ~= t.read_file(cached[1]), 'cache file was not updated')
    assert(old == t.read_file(link), 'cache file was modified in place')
  end)

  it('handles % signs in modpath #24491', function()
    exec_lua [[
      vim.loader.enable()
    ]]

    local tmp = t.tmpname(false)
    assert(t.mkdir(tmp))
    assert(t.mkdir(tmp .. '/%'))
    local tmp1 = tmp .. '/%/x'
    local tmp2 = tmp .. '/%%x'

    t.write_file(tmp1, 'return 1', true)
    t.write_file(tmp2, 'return 2', true)
    vim.uv.fs_utime(tmp1, 0, 0)
    vim.uv.fs_utime(tmp2, 0, 0)
    eq(1, exec_lua('return loadfile(...)()', tmp1))
    eq(2, exec_lua('return loadfile(...)()', tmp2))
  end)

  it('indents error message #29809', function()
    local errmsg = exec_lua [[
      vim.loader.enable()
      local _, errmsg = pcall(require, 'non_existent_module')
      return errmsg
    ]]
    local errors = vim.split(errmsg, '\n')
    eq("\tcache_loader: module 'non_existent_module' not found", errors[3])
    eq("\tcache_loader_lib: module 'non_existent_module' not found", errors[4])
  end)
end)
