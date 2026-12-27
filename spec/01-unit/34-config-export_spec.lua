describe("kong config db_export file close", function()
  local function run(export_ok, export_err, close_ok, close_err)
    local close_count, exit_code = 0, nil
    local db = {}
    local yes = function() return true end
    local noop = function() end
    db.init_connector = yes
    db.connect = yes
    db.vaults = { load_vault_schemas = yes }
    db.plugins = { load_plugin_schemas = yes }

    local fd = {
      close = function()
        close_count = close_count + 1
        return close_ok, close_err
      end,
    }
    local deps = {
      ["kong.db"] = { new = function() return db end },
      ["kong.cmd.utils.log"] = { disable = noop, enable = noop },
      ["pl.path"] = { abspath = function(path) return path end, exists = function() return false end },
      ["pl.file"] = { access_time = function() return nil end },
      ["kong.global"] = { new = function() return {} end, init_pdk = noop },
      ["kong.db.declarative"] = {
        new_config = function() return {} end,
        export_from_db = function(file)
          assert.equals(fd, file)
          return export_ok, export_err
        end,
      },
      ["kong.conf_loader"] = function()
        return { database = "postgres", lua_package_path = "", kong_env = "unused" }
      end,
      ["kong.templates.kong_yml"] = "",
    }

    local env = setmetatable({
      require = function(name) return assert(deps[name], name) end,
      io = { open = function() return fd end },
      os = { exit = function(code) exit_code = code end },
      package = { path = "" },
      _G = {},
    }, { __index = _G })

    local command = setfenv(assert(loadfile("kong/cmd/config.lua")), env)()
    local ok, err = pcall(command.execute, { command = "db_export", "output.yml" })
    return ok, err, close_count, exit_code
  end

  it("exits successfully when export and close succeed", function()
    local ok, err, closes, code = run(true, nil, true)
    assert.is_true(ok)
    assert.is_nil(err)
    assert.equals(1, closes)
    assert.equals(0, code)
  end)

  it("reports close errors instead of exiting successfully", function()
    local ok, err, closes, code = run(true, nil, nil, "simulated close error")
    assert.is_false(ok)
    assert.matches("simulated close error", err, nil, true)
    assert.equals(1, closes)
    assert.is_nil(code)
  end)

  it("closes the file after an export error and preserves that error", function()
    local ok, err, closes, code = run(nil, "simulated write error", nil, "simulated close error")
    assert.is_false(ok)
    assert.matches("simulated write error", err, nil, true)
    assert.not_matches("simulated close error", err, nil, true)
    assert.equals(1, closes)
    assert.is_nil(code)
  end)
end)
