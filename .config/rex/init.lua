local terminal = "com.superlogical.terminal"
local shell = "com.superlogical.terminal.shell"

-- The focused terminal's directory: what its shell last reported, or else
-- the working directory of the program running in it.
local function focused_cwd(ctx)
  if ctx.block_id == nil then return nil end
  local pwd = rex.block.call(terminal, "pwd", { block_id = ctx.block_id })
  if pwd and pwd.pwd and pwd.pwd ~= "" then return pwd.pwd end
  local proc = rex.block.call(terminal, "process", { block_id = ctx.block_id })
  return proc and proc.foreground and proc.foreground.cwd
end

local function claude_block(ctx)
  return rex.layout.block{
    flavor = shell,
    options = {
      -- An interactive zsh reads .zshrc, so claude gets its PATH and alias.
      command = { "zsh", "-ic", "claude" },
      shell = "none",
      cwd = focused_cwd(ctx),
    },
  }
end

rex.action{
  name = "claude_tab",
  title = "New Claude Tab",
  category = "Claude",
  run = function(ctx, args)
    local w, err = rex.session.new_window{ layout = claude_block(ctx) }
    if err ~= nil then error(err, 0) end
    return { window_id = w.window_id }
  end,
}

-- Split like cmd+enter (best fit): side by side if the focused pane is at
-- least as wide as it is tall in pixels, otherwise one above the other.
rex.action{
  name = "claude_pane",
  title = "New Claude Pane",
  category = "Claude",
  run = function(ctx, args)
    local direction = "horizontal"
    if ctx.block_id ~= nil then
      local s = rex.block.call(terminal, "size", { block_id = ctx.block_id })
      if s and s.columns and s.cell_width_px
          and s.columns * s.cell_width_px < s.rows * s.cell_height_px then
        direction = "vertical"
      end
    end
    local r, err = rex.session.new_split{
      anchor_id = ctx.block_id,
      direction = direction,
      side = "after",
      focus = true,
      layout = claude_block(ctx),
    }
    if err ~= nil then error(err, 0) end
    return { block_ids = r.block_ids }
  end,
}

-- Workspaces: a jj workspace opened in a rex tab or session, managed by the
-- workspace script next to this file. Workspaces live in ~/w/<project>/<name>.
local workspace_script = os.getenv("HOME") .. "/.config/rex/workspace"

local function workspace_cmd(args)
  local argv = { workspace_script }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local r, err = rex.exec(argv, { timeout = 120 })
  if r == nil then error(err, 0) end
  if not r.ok then error("workspace " .. args[1] .. ": " .. r.stderr, 0) end
  return r.stdout
end

local function lines(text)
  local out = {}
  for line in text:gmatch("[^\n]+") do
    local fields = {}
    for f in (line .. "\t"):gmatch("([^\t]*)\t") do fields[#fields + 1] = f end
    out[#out + 1] = fields
  end
  return out
end

local function shell_quote(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function url_path(url)
  local p = url:gsub("^file://[^/]*", "")
  return (p:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

-- Every directory the session's terminals are in, each with its window: what
-- each shell reported, and the working directory of each process in it.
-- Returns nil and an error if the session can't be read, so the caller knows
-- the list is incomplete. Another session's blocks can only be read while
-- attached to it, with its session_id passed along. Attach only when needed,
-- and never detach: from the app, these calls share the app's connection, and
-- detaching would cut the app off from the session.
local function session_dirs(session_id)
  local list, err = rex.call("session.list_blocks", { session_id = session_id })
  if list == nil then
    local _, aerr = rex.call("session.attach", { session_id = session_id })
    if aerr ~= nil then return nil, aerr end
    list, err = rex.call("session.list_blocks", { session_id = session_id })
  end
  local dirs = {}
  if list ~= nil then
    for _, b in ipairs(list.blocks or {}) do
      if b.creator_name == terminal then
        local function add(path) dirs[#dirs + 1] = { path = path, window_id = b.window_id } end
        local args = { block_id = b.block_id, session_id = session_id }
        local pwd = rex.block.call(terminal, "pwd", args)
        if pwd and pwd.pwd and pwd.pwd ~= "" then add(url_path(pwd.pwd)) end
        local proc, perr = rex.block.call(terminal, "process", args)
        if proc == nil then
          err = perr
        else
          if proc.foreground and proc.foreground.cwd then add(proc.foreground.cwd) end
          for _, a in ipairs(proc.ancestors or {}) do
            if a.cwd then add(a.cwd) end
          end
        end
      end
    end
  end
  if err ~= nil then return nil, err end
  return dirs
end

-- Every session and the directories it's in. complete is false when some
-- session couldn't be read.
local function all_sessions()
  local out, complete = {}, true
  local list = rex.call("session.list", {})
  if list == nil then return out, false end
  for _, s in ipairs(list.sessions or {}) do
    local dirs, err = session_dirs(s.session_id)
    if dirs == nil then
      complete = false
      rex.log("warn", "workspace: can't read session " .. s.label .. ": " .. tostring(err))
      dirs = {}
    end
    out[#out + 1] = { id = s.session_id, dirs = dirs }
  end
  return out, complete
end

-- The session and window a workspace is open in, if any.
local function find_open(sessions, path)
  for _, s in ipairs(sessions) do
    for _, d in ipairs(s.dirs) do
      if d.path == path or d.path:sub(1, #path + 1) == path .. "/" then
        return s.id, d.window_id
      end
    end
  end
end

-- Calls on a session other than the action's own need it attached.
local function create_session(label)
  local s, err = rex.call("session.create", { label = label })
  if s == nil then error(err, 0) end
  local _, aerr = rex.call("session.attach", { session_id = s.session_id })
  if aerr ~= nil then error(aerr, 0) end
  return s.session_id
end

-- A Claude tab. A new workspace with git submodules also gets a Submodules
-- pane below it (or a tab, with submodules_tab) that checks them out, and
-- closes itself if that succeeds.
local function open_workspace_windows(session_id, path, init_submodules, submodules_tab)
  local claude, err = rex.session.new_window{
    session_id = session_id,
    focus = true,
    layout = rex.layout.block{
      flavor = shell,
      options = { command = { "zsh", "-ic", "claude" }, shell = "none", cwd = path },
    },
  }
  if err ~= nil then error(err, 0) end
  local gitmodules = io.open(path .. "/.gitmodules")
  if init_submodules and gitmodules then
    gitmodules:close()
    local script = shell_quote(workspace_script) .. " submodules " .. shell_quote(path) ..
      ' || { echo; echo "Submodule checkout failed. Press Return to close."; read -r _; }'
    local layout = rex.layout.block{
      flavor = shell,
      options = { command = { "/bin/bash", "-c", script }, shell = "none", cwd = path },
    }
    if submodules_tab then
      rex.session.new_window{ session_id = session_id, focus = false, layout = layout }
    else
      rex.session.new_split{
        session_id = session_id,
        anchor_id = claude.block_ids[1],
        direction = "vertical",
        side = "after",
        ratio = 0.75,
        focus = false,
        layout = layout,
      }
    end
  end
  return claude.window_id
end

-- Pick a workspace or a project to make a new one in. A workspace that's
-- already open is shown where it is. Otherwise it opens in a new tab in the
-- current session, or in a new session named after it when where is "session".
local function pick_workspace(ctx, where)
  local sessions, complete = all_sessions()

  -- Remove workspaces with nothing in them, unless a session is using them.
  -- Skip it if some session couldn't be read: it might be using one.
  if complete then
    local gc = { "gc" }
    for _, s in ipairs(sessions) do
      for _, d in ipairs(s.dirs) do gc[#gc + 1] = d.path end
    end
    if #gc > 1 then workspace_cmd(gc) end
  end

  local items = {}
  for _, w in ipairs(lines(workspace_cmd{ "ls" })) do
    local project, name, path, state, desc = w[1], w[2], w[3], w[4], w[5]
    local open = find_open(sessions, path) ~= nil
    local detail = open and "open" or (state == "changed" and "changes" or nil)
    items[#items + 1] = {
      id = "ws\t" .. path, title = name, icon = "branch", detail = detail,
      subtitle = project .. " · " .. (desc ~= "" and desc or "no description"),
    }
  end
  for _, p in ipairs(lines(workspace_cmd{ "projects" })) do
    items[#items + 1] = { id = "new\t" .. p[2], title = "New " .. p[1] .. " workspace", icon = "plus" }
  end

  local title = where == "session" and "Workspace in New Session" or "Workspace in New Tab"
  local choice = rex.ui.pick{ title = title, placeholder = "Filter workspaces and projects", items = items }
  if choice == nil then return end
  local kind, path = choice:match("^(%a+)\t(.*)$")

  local session_id, window_id
  local fresh = kind == "new"
  if fresh then
    path = workspace_cmd({ "new", path }):gsub("%s+$", "")
  else
    session_id, window_id = find_open(sessions, path)
  end
  if session_id == nil then
    if where == "session" then
      session_id = create_session(path:match("([^/]+)$"))
    else
      session_id = ctx.session_id
    end
    window_id = open_workspace_windows(session_id, path, fresh, where == "session")
  end

  rex.client.queue("session.select", { session_id = session_id, window_id = window_id })
end

rex.action{
  name = "workspace_tab",
  title = "Workspace in New Tab…",
  category = "Workspaces",
  keywords = "jj workspace project new",
  run = function(ctx, args) pick_workspace(ctx, "tab") end,
}

rex.action{
  name = "workspace_session",
  title = "Workspace in New Session…",
  category = "Workspaces",
  keywords = "jj workspace project new",
  run = function(ctx, args) pick_workspace(ctx, "session") end,
}

rex.bind("ctrl+cmd+t", "claude_tab")
rex.bind("ctrl+cmd+enter", "claude_pane")
rex.bind("ctrl+cmd+n", "workspace_tab")
rex.bind("ctrl+shift+cmd+n", "workspace_session")
