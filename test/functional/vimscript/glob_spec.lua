local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local describe, it, before_each, after_each, finally =
  t.describe, t.it, t.before_each, t.after_each, t.finally
local clear, command, eval, eq = n.clear, n.command, n.eval, t.eq
local mkdir = t.mkdir

describe('glob()', function()
  before_each(function()
    clear()
    mkdir('test-glob')

    -- Long path might cause "Press ENTER" prompt; use :silent to avoid it.
    command('silent cd test-glob')
  end)

  after_each(function()
    vim.uv.fs_rmdir('test-glob')
  end)

  it("glob('.*') returns . and .. ", function()
    eq({ '.', '..' }, eval("glob('.*', 0, 1)"))
    -- Do it again to verify scandir_next_with_dots() internal state.
    eq({ '.', '..' }, eval("glob('.*', 0, 1)"))
  end)
  it("glob('*') returns an empty list ", function()
    eq({}, eval("glob('*', 0, 1)"))
    -- Do it again to verify scandir_next_with_dots() internal state.
    eq({}, eval("glob('*', 0, 1)"))
  end)

  it('finds the same with and without $NVIM_FAST_START', function()
    local root = vim.fs.normalize(t.tmpname(false))
    finally(function()
      vim.uv.fs_unlink(root .. '/link')
      vim.uv.fs_unlink(root .. '/broken')
      n.rmdir(root)
    end)
    for _, dir in ipairs({ '', '/a', '/a/b', '/a/b.vim', '/.hidden', '/empty', '/target' }) do
      mkdir(root .. dir)
    end
    for _, file in ipairs({ 'x.vim', 'a/x.vim', 'a/b/x.vim', 'a/b.vim/y', '.hidden/x.vim', '.z' }) do
      t.write_file(root .. '/' .. file, '')
    end
    -- Junctions on Windows, symlinks need extra rights there.
    local link_flags = { dir = true, junction = true }
    assert(vim.uv.fs_symlink(root .. '/a', root .. '/link', link_flags))
    assert(vim.uv.fs_symlink(root .. '/target', root .. '/broken', link_flags))
    vim.uv.fs_rmdir(root .. '/target')

    local patterns = { '*', '**', '**/*', '**/*.vim', '**/x.vim', '*/', '*/*', '*/x.vim', '.*' }
    vim.list_extend(patterns, { '.*/*', '.**', 'x.vim/*', 'x.vim/**', '**/b*/**', '**1/*', 'no/**' })
    local names = { '', 'x.vim', 'a', 'a/', 'broken', 'link/x.vim', 'no', 'no/x', 'x.vim/y' }

    --- @param fast_start string
    local function find(fast_start)
      clear({ env = { NVIM_FAST_START = fast_start } })
      return n.exec_lua(function()
        local rv = {} --- @type table<string, any>
        for _, pattern in ipairs(patterns) do
          rv['glob ' .. pattern] = vim.fn.glob(root .. '/' .. pattern, true, true)
        end
        for _, name in ipairs(names) do
          rv['readable ' .. name] = vim.fn.filereadable(root .. '/' .. name)
        end
        return rv
      end)
    end
    local expected = find('0')
    eq(true, #expected['glob **/*.vim'] >= 4)
    eq(1, expected['readable x.vim'])
    eq(expected, find('1'))
  end)
end)

describe('glob() with $ and ~ mixed with wildcards', function()
  before_each(function()
    clear()
    mkdir('test-wild')
    command('silent cd test-wild')
    -- Names containing literal '$' and '~'.
    command([[call writefile([], 'a$b.txt')]])
    command([[call writefile([], 'a$c.txt')]])
    mkdir('test-wild/d~e')
    command([[call writefile([], 'd~e/f.txt')]])
  end)

  after_each(function()
    n.rmdir('test-wild')
  end)

  it('$VAR is expanded before the trailing wildcard is globbed', function()
    command('let $WILDDIR = "d~e"')
    eq({ 'd~e/f.txt' }, eval([[glob('$WILDDIR/*', 0, 1)]]))
  end)

  it("wildcard descends through a component containing '~'", function()
    eq({ 'd~e/f.txt' }, eval([[glob('d~e/*', 0, 1)]]))
  end)

  it("'~' mid-component combined with a wildcard", function()
    eq({ 'd~e' }, eval([[glob('d~*', 0, 1)]]))
  end)
end)
