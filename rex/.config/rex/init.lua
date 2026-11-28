-- Rex configuration. The move mode matches the tmux, Neovim and AeroSpace ones.

local session = rex.session

local axis = { left = "h", right = "h", up = "v", down = "v" }
local forward = { right = true, down = true }
local direction_name = { h = "horizontal", v = "vertical" }

--- Returns a layout as levels: nested splits in one direction join into one node, as in tmux.
local function levels(node)
  if node.block_id then
    return { kind = "leaf", id = node.block_id }
  end
  local kind = node.split.direction == "vertical" and "v" or "h"
  local tree = { kind = kind, id = node.split.split_id, kids = {} }
  for _, child in ipairs({ node.split.before, node.split.after }) do
    local kid = levels(child)
    if kid.kind == kind then
      for _, grandchild in ipairs(kid.kids) do
        table.insert(tree.kids, grandchild)
      end
    else
      table.insert(tree.kids, kid)
    end
  end
  return tree
end

--- Returns the steps from `tree` down to the block, each a node and the index of the child taken.
local function path_to(tree, block, path)
  if tree.kind == "leaf" then
    return tree.id == block and path or nil
  end
  for index, kid in ipairs(tree.kids) do
    table.insert(path, { node = tree, index = index })
    if path_to(kid, block, path) then
      return path
    end
    table.remove(path)
  end
end

--- Returns the tiled layout of the window that holds the block, and the path to the block.
local function find(view, block)
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      if layer.kind == "tiled" and layer.layout then
        local tree = levels(layer.layout)
        local path = path_to(tree, block, {})
        if path then
          return tree, path, window
        end
      end
    end
  end
end

--- Returns where a level move puts the block: the node to go beside, the split direction and the side.
--- The block enters the neighbour in `dir`, or leaves its split when it has no neighbour there.
local function level_move(root, path, dir)
  local want, ahead = axis[dir], forward[dir] == true
  local side = ahead and "after" or "before"
  local parent, index = path[#path].node, path[#path].index
  if parent.kind == want then
    local target = parent.kids[index + (ahead and 1 or -1)]
    if target and target.kind == "leaf" then
      return target, want == "h" and "v" or "h", "after"
    elseif target then
      return target.kids[#target.kids], target.kind, "after"
    end
  end
  for i = #path - 1, 1, -1 do
    local step = path[i]
    if step.node.kind == want then
      return step.node.kids[step.index], want, side
    end
  end
  if parent == root and root.kind == want then
    return nil
  end
  return root, want, side
end

--- Puts the block in a new split beside `node`, which may be a block or a split.
local function place(ctx, node, direction, side)
  local split = { direction = direction_name[direction], side = side }
  if node.kind == "leaf" then
    split.block_id, split.anchor_block_id = ctx.block_id, node.id
    return session.move_block(split)
  end
  -- Rex only moves a block beside another block, so a placeholder takes the place first
  split.anchor_id, split.layout = node.id, { block = { flavor = "com.superlogical.fs.fs" } }
  local created, err = session.new_split(split)
  if not created then
    return nil, err
  end
  local placeholder = created.block_ids[1]
  session.swap_blocks({ block_id = ctx.block_id, other_block_id = placeholder })
  return rex.call("block.close", { session_id = ctx.session_id, block_id = placeholder })
end

rex.action({
  name = "move_pane_level",
  title = "Move Pane Into or Out of a Split",
  category = "Pane",
  args = { direction = "string" },
  run = function(ctx, args)
    local root, path = find(session.view({}), ctx.block_id)
    if not root or #path == 0 or not axis[args.direction] then
      return
    end
    local node, direction, side = level_move(root, path, args.direction)
    if node then
      place(ctx, node, direction, side)
      session.focus_block({ block_id = ctx.block_id })
    end
  end,
})

rex.action({
  name = "move_pane_to_tab",
  title = "Move Pane to Tab Number",
  category = "Pane",
  args = { index = "integer", follow = "boolean?" },
  run = function(ctx, args)
    local view = session.view({})
    local window = (view.windows or {})[args.index]
    if not window or not window.focused_block_id then
      return
    end
    local _, _, current = find(view, ctx.block_id)
    if current and current.window_id == window.window_id then
      return
    end
    session.move_block({
      block_id = ctx.block_id,
      anchor_block_id = window.focused_block_id,
      direction = "horizontal",
      side = "after",
    })
    if args.follow ~= false then
      session.focus_block({ block_id = ctx.block_id })
    end
  end,
})

-- The active key modes, latest last, for programs such as rex-web that Rex doesn't tell about modes
local modes_file = os.getenv("HOME") .. "/.cache/rex-modes"

local function read_modes()
  local modes, file = {}, io.open(modes_file, "r")
  if file then
    for name in file:read("*a"):gmatch("%S+") do
      table.insert(modes, name)
    end
    file:close()
  end
  return modes
end

local function write_modes(modes)
  local file = io.open(modes_file, "w")
  if file then
    file:write(table.concat(modes, " "))
    file:close()
  end
end

write_modes({})

rex.action({
  name = "enter_mode",
  title = "Enter Key Mode",
  args = { name = "string" },
  run = function(_, args)
    local modes = read_modes()
    table.insert(modes, args.name)
    write_modes(modes)
    rex.client.queue("client.mode.enter", { name = args.name })
  end,
})

rex.action({
  name = "exit_mode",
  title = "Leave Key Mode",
  run = function()
    local modes = read_modes()
    table.remove(modes)
    write_modes(modes)
    rex.client.queue("client.mode.exit")
  end,
})

rex.action({
  name = "exit_all_modes",
  title = "Leave All Key Modes",
  run = function()
    write_modes({})
    rex.client.queue("client.mode.exit_all")
  end,
})

-- Two sticky modes as in AeroSpace. Escape leaves only the latest mode, so it goes from move back to select.
local directions = { h = "left", j = "down", k = "up", l = "right" }

-- Select mode: hjkl focuses, ` and ctrl+` cycle panes, 1-9 shows a tab, m enters move mode
rex.mode("select", { exclusive = true })
rex.bind("alt+cmd+;", "enter_mode", { name = "select" })
for key, dir in pairs(directions) do
  rex.bind("select/" .. key, "pane.focus." .. dir)
end
rex.bind("select/`", "pane.focus_next")
rex.bind("select/ctrl+`", "pane.focus_previous")
for index = 1, 9 do
  rex.bind("select/" .. index, "client.tab.goto", { index = index })
end
rex.bind("select/m", "enter_mode", { name = "move" })

-- Move mode: hjkl reorders, HJKL changes level, alt+hjkl resizes, 1-9 sends to a tab and follows, shift+1-9 only sends
rex.mode("move", { exclusive = true })
for key, dir in pairs(directions) do
  rex.bind("move/" .. key, "pane.move." .. dir)
  rex.bind("move/shift+" .. key, "move_pane_level", { direction = dir })
  rex.bind("move/alt+" .. key, "pane.resize", { direction = dir })
end
for index = 1, 9 do
  rex.bind("move/" .. index, "move_pane_to_tab", { index = index })
  rex.bind("move/shift+" .. index, "move_pane_to_tab", { index = index, follow = false })
end

for _, mode in ipairs({ "select", "move" }) do
  rex.bind(mode .. "/escape", "exit_mode")
  rex.bind(mode .. "/q", "exit_all_modes")
  rex.bind(mode .. "/ctrl+c", "exit_all_modes")
end
