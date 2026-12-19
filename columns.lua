-- columns: a scrolling layout where every column has its own inner layout.
--
-- Use it with `general.layout = "lua:columns"`. Windows sit in columns on an
-- endless horizontal tape, like the built-in scrolling layout, but each column
-- arranges its own windows with an inner layout: dwindle, center or master
-- (see INNER below to add more).
--
-- Focus a column by focusing any window in it. A column can be locked: new
-- windows then open in it, and focus/move keys stay inside it.
--
-- With cfg.frames on, the frame of every visible column with more than one
-- window (or that is locked) is written to cfg.frame_file (per monitor, in monitor coordinates)
-- for the hypr-column-frames overlay to draw, and those columns' windows are
-- inset by cfg.frame_padding to make room for it.
--
-- The focused column and the locked column are shown with border colours:
-- their windows get the tags below, and window rules colour tagged windows
-- (the Home Manager module in nix/ adds them).
--
-- After every change the columns are saved to cfg.state_file: their order,
-- width, inner layout, lock, and the order, splits and sizes of the windows in
-- them. A config reload (e.g. after a rebuild) restarts this script, which
-- reads the file back, so every window returns to where it was. The file names
-- the Hyprland instance, so a restarted Hyprland ignores it.
-- Every window also carries a colid_<n> tag naming its column, kept by
-- Hyprland across reloads: without the file, the columns (and the lock) are
-- rebuilt from those, with default sizes.
--
-- Layout messages (send with hl.dsp.layout("..."))
--   focus l|r|u|d      l/r: neighbouring column, u/d: window in this column
--                      (locked column: all four cycle inside it)
--   focuscol l|r       focus the neighbouring column even when locked; the
--                      lock moves with you
--   move  l|r|u|d      l/r: move the whole column, u/d: reorder in this column
--                      (locked column: all four reorder inside it)
--   movewin l|r        move the active window into the neighbouring column
--                      (a new one at the ends)
--   swapcol l|r        swap this column with its neighbour
--   expel              put the active window in a new column to the right
--   master             make the active window its column's first (the master
--                      in the master layout)
--   colresize <f>|+conf|-conf   set column width, or step through presets.
--                      Columns stretch to fill spare room until resized; after
--                      that their width is kept as set.
--   resize <dx> <dy>   resize the active window inside its column, by
--                      fractions of the screen (e.g. resize 0.05 0 is 5% wider).
--                      Moves the split beside it (dwindle), the master/stack
--                      line or stack share (master), or the main window's
--                      width (center). With nothing to move sideways, dx
--                      resizes the column instead.
--   lock               lock / unlock the focused column
--   inner next|prev|<name>     change this column's inner layout
--                      (dwindle, center, master)
--
-- Lua 5.1 compatible.

local cfg = {
  col_width    = 0.5,                -- width of a new column (fraction of the screen)
  presets      = { 0.5, 0.667, 1.0 }, -- widths for colresize +conf / -conf
  follow_focus = true,               -- scroll to keep the focused column on screen
  scroll_on_hover = false,           -- also scroll when focus-follows-mouse moves to another column
  close_hold = 0,                    -- ms to keep the view still after a window closes, so a
                                     -- close animation plays out before the view scrolls
                                     -- (e.g. the close shader's @duration)
  close_hold_plugin = "HyprWindowShade", -- ...and only while this plugin is loaded (nil: always)
  default_inner = "dwindle",
  dwindle_ratio = 0.5,
  master_ratio = 0.6,                -- master layout: the master window's share of the column
  center_size = 1.0,                 -- center layout: main window's share of the column
                                     -- width; its height fills what the cards leave
  center_offset = { 0, 0 },          -- center layout: shift of the main window, px
  card_gap     = 16,                 -- center layout: px between the edges of stacked cards
  center_margin = 6,                 -- center layout: px between the main window's sides and
                                     -- the column's inner edge (about 8px from the frame)
  card_margin  = 14,                 -- center layout: px between the cards' sides and the
                                     -- column's inner edge (about 16px from the frame)
  tag_focus    = "col_focus",        -- tag on windows in the focused column
  tag_locked   = "col_locked",       -- tag on windows in the locked column
  tag_col      = "colid_",           -- prefix of the per-window column tag
  frames       = true,               -- export column frames for the overlay
  tag_framed   = "col_framed",       -- windows in a framed column (a window rule
                                     -- gives them thinner borders)
  frame_padding = 8,                 -- room inside each column for its frame, px
  frame_file   = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/hypr-columns.json",
  state_file   = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/hypr-columns-state.lua",
                                     -- saved columns, read back after a config reload
                                     -- (false: don't save)
  instance     = os.getenv("HYPRLAND_INSTANCE_SIGNATURE") or "",
                                     -- the state file is only used by this Hyprland instance
  tag_bg       = "col_bg",           -- windows behind the main window in an
                                     -- overlapping layout (center); a window
                                     -- rule gives them no_follow_mouse
}

-- Settings can be overridden by a global COLUMNS_CFG table (used by the tests).
for k, v in pairs(rawget(_G, "COLUMNS_CFG") or {}) do cfg[k] = v end

---------------------------------------------------------------------------
-- Inner layouts. Each one places the targets `ts` inside `box`.
-- `focus` is the index (in ts) of the column's main window: the one last
-- focused by keyboard, click or a new window (not by focus-follows-mouse).
-- `col` is the column's state table (for anything the layout wants to
-- remember) and `keys` are the stable ids of `ts`.
-- To add one: register_inner("name", function(ts, box, focus, col, keys) ... end, opts)
--   opts.on_top: raise the main window above the column's other windows (for
--                layouts where windows overlap)
---------------------------------------------------------------------------

local INNER, INNER_ORDER, INNER_OPTS = {}, {}, {}

local function register_inner(name, fn, opts)
  if not INNER[name] then INNER_ORDER[#INNER_ORDER + 1] = name end
  INNER[name] = fn
  INNER_OPTS[name] = opts or {}
end

-- The inner layout a column uses (the default if its own isn't registered).
local function inner_of(col)
  return INNER[col.inner] and col.inner or cfg.default_inner
end

-- Dwindle tree: a binary tree per column, like Hyprland's dwindle layout.
-- A leaf is { leaf = key }; a split is { a, b, side, ratio } where side = true
-- means a | b (side by side) and false means a over b.

local function tree_leaves(n, out)
  out = out or {}
  if not n then return out end
  if n.leaf then
    out[#out + 1] = n.leaf
  else
    tree_leaves(n.a, out)
    tree_leaves(n.b, out)
  end
  return out
end

-- The leaf holding key, and its parent.
local function tree_find(n, key, parent)
  if not n then return nil end
  if n.leaf then
    if n.leaf == key then return n, parent end
    return nil
  end
  local f, p = tree_find(n.a, key, n)
  if f then return f, p end
  return tree_find(n.b, key, n)
end

local function split_box(b, side, ratio)
  if side then
    local w1 = b.w * ratio
    return { x = b.x, y = b.y, w = w1, h = b.h }, { x = b.x + w1, y = b.y, w = b.w - w1, h = b.h }
  end
  local h1 = b.h * ratio
  return { x = b.x, y = b.y, w = b.w, h = h1 }, { x = b.x, y = b.y + h1, w = b.w, h = b.h - h1 }
end

local function tree_box(n, key, b)
  if n.leaf then return (n.leaf == key) and b or nil end
  local ba, bb = split_box(b, n.side, n.ratio)
  return tree_box(n.a, key, ba) or tree_box(n.b, key, bb)
end

-- The splits above key's leaf, root first: { node, in_a, box } where box is
-- the split's box when the whole tree fills b.
local function tree_path(n, key, b, out)
  out = out or {}
  if n.leaf then return (n.leaf == key) and out or nil end
  local ba, bb = split_box(b, n.side, n.ratio)
  out[#out + 1] = { node = n, in_a = true, box = b }
  if tree_path(n.a, key, ba, out) then return out end
  out[#out].in_a = false
  if tree_path(n.b, key, bb, out) then return out end
  out[#out] = nil
  return nil
end

-- Insert key by splitting the leaf of `near` (the window that was focused when
-- it opened), or the last leaf. The split goes along the longer side of that
-- leaf's box on screen right now, and is then kept.
local function tree_insert(st, key, near, box, dir)
  if not st.tree then
    st.tree = { leaf = key }
    return
  end
  local target = (near and tree_find(st.tree, near)) and near or nil
  if not target then
    local leaves = tree_leaves(st.tree)
    target = leaves[#leaves]
  end
  local node = tree_find(st.tree, target)
  local b = tree_box(st.tree, target, box)
  node.leaf = nil
  node.a, node.b = { leaf = target }, { leaf = key }
  node.side, node.ratio = b.w >= b.h, cfg.dwindle_ratio
  -- a window dropped on the top or bottom half goes above or below it
  if dir == "above" then node.a, node.b, node.side = node.b, node.a, false
  elseif dir == "below" then node.side = false end
end

-- Remove key; its sibling takes over the parent's space.
local function tree_remove(st, key)
  local node, parent = tree_find(st.tree, key)
  if not node then return end
  if not parent then
    st.tree = nil
    return
  end
  local sib = (parent.a == node) and parent.b or parent.a
  for k in pairs(parent) do parent[k] = nil end
  for k, v in pairs(sib) do parent[k] = v end
end

local function tree_swap(st, k1, k2)
  local n1 = st.tree and tree_find(st.tree, k1)
  local n2 = st.tree and tree_find(st.tree, k2)
  if n1 and n2 then n1.leaf, n2.leaf = k2, k1 end
end

-- Bring the tree in `st` in line with `keys`: drop leaves that left, insert
-- new keys next to the window recorded in st.hint[key].
local function tree_sync(st, keys, box)
  local present = {}
  for _, k in ipairs(keys) do present[k] = true end
  for _, k in ipairs(tree_leaves(st.tree)) do
    if not present[k] then tree_remove(st, k) end
  end
  local have = {}
  for _, k in ipairs(tree_leaves(st.tree)) do have[k] = true end
  st.hint = st.hint or {}
  for _, k in ipairs(keys) do
    if not have[k] then
      tree_insert(st, k, st.hint[k], box, st.hint_dir and st.hint_dir[k])
      have[k] = true
    end
    st.hint[k] = nil
    if st.hint_dir then st.hint_dir[k] = nil end
  end
end

local function tree_place(n, b, by)
  if n.leaf then
    local t = by[n.leaf]
    if t then t:place(b) end
    return
  end
  local ba, bb = split_box(b, n.side, n.ratio)
  tree_place(n.a, ba, by)
  tree_place(n.b, bb, by)
end

-- Hyprland-style dwindle: a new window splits the window that was focused when
-- it opened, along the longer side of that window on screen; closing a window
-- gives its space back to its neighbour. Each split's direction is decided
-- when it is made and then kept, like dwindle:preserve_split, so other
-- columns opening or closing don't rearrange windows inside this one.
register_inner("dwindle", function(ts, box, _, col, keys)
  tree_sync(col, keys, box)
  local by = {}
  for i, k in ipairs(keys) do by[k] = ts[i] end
  if col.tree then tree_place(col.tree, box, by) end
end)

-- Like pyprland's layout_center: the main window is big and centered on top
-- (center_size of the column width, center_margin px in from its sides,
-- shifted by center_offset). The other windows are stacked behind it like
-- cards, as tall as it and card_margin px in from the sides: the first half
-- peek out above it, the rest below, each card_gap px further out, and the
-- main window's height fills the rest. Focus another window in the column
-- (keyboard or click) to bring it to the center.
register_inner("center", function(ts, box, focus, col, keys)
  if #ts == 1 then
    ts[1]:place(box)
    col.cards = nil
    return
  end
  local bg = {}
  for i = 1, #ts do
    if i ~= focus then bg[#bg + 1] = i end
  end
  local n_up = math.floor(#bg / 2)
  local n_down = #bg - n_up
  -- the cards' strips, at most a third of the column on each side
  local gap = cfg.card_gap or 16
  local up_step = n_up > 0 and math.min(gap, box.h / 3 / n_up) or 0
  local down_step = n_down > 0 and math.min(gap, box.h / 3 / n_down) or 0

  local size = col.center_size or cfg.center_size
  local fw = type(size) == "table" and size[1] or size
  local m = cfg.center_margin or 0
  local w = math.min(box.w * fw, box.w - 2 * m)
  local off = cfg.center_offset or { 0, 0 }
  -- a side with no cards keeps the margin there too
  local top = n_up > 0 and n_up * up_step or m
  local bottom = n_down > 0 and n_down * down_step or m
  local main = { x = box.x + (box.w - w) / 2 + off[1], y = box.y + top + off[2],
                 w = w, h = box.h - top - bottom }
  local cm = cfg.card_margin or 0
  local cx, cw, ch = box.x + cm, box.w - 2 * cm, main.h
  col.cards = {}                       -- farthest first: the stacking order, bottom to top
  for k, i in ipairs(bg) do
    local y, dist
    if k <= n_up then
      dist = k
      y = main.y - dist * up_step
    else
      dist = k - n_up
      y = main.y + main.h + dist * down_step - ch
    end
    ts[i]:place({ x = cx, y = y, w = cw, h = ch })
    col.cards[#col.cards + 1] = { key = keys[i], dist = dist }
  end
  table.sort(col.cards, function(a, b) return a.dist > b.dist end)
  ts[focus]:place(main)
end, { on_top = true })

-- Master-stack, like Hyprland's master layout: the column's first window is
-- the master (master_ratio of the column), the others share the rest. In a
-- wide column the master is on the left and the stack beside it; in a tall
-- one the master is on top. The "master" message makes the focused window the
-- master. The resize message sets the column's own col.master_ratio, and each
-- stack window's share of the stack (col.weights, relative; 1 when unset).
local function stack_weights(col, keys)
  local ws, sum = {}, 0
  for i = 2, #keys do
    ws[i] = (col.weights and col.weights[keys[i]]) or 1
    sum = sum + ws[i]
  end
  return ws, sum
end

register_inner("master", function(ts, box, _, col, keys)
  if #ts == 1 then
    ts[1]:place(box)
    return
  end
  local ratio = col.master_ratio or cfg.master_ratio
  local ws, sum = stack_weights(col, keys)
  if box.w >= box.h then
    local mw = box.w * ratio
    ts[1]:place({ x = box.x, y = box.y, w = mw, h = box.h })
    local y = box.y
    for i = 2, #ts do
      local h = box.h * ws[i] / sum
      ts[i]:place({ x = box.x + mw, y = y, w = box.w - mw, h = h })
      y = y + h
    end
  else
    local mh = box.h * ratio
    ts[1]:place({ x = box.x, y = box.y, w = box.w, h = mh })
    local x = box.x
    for i = 2, #ts do
      local w = box.w * ws[i] / sum
      ts[i]:place({ x = x, y = box.y + mh, w = w, h = box.h - mh })
      x = x + w
    end
  end
end)

---------------------------------------------------------------------------
-- State
--
-- Windows are tracked by stable id. A target can be a group (tabs); all of its
-- members map to the same column, and the column's window order uses the
-- first member it already knows.
---------------------------------------------------------------------------

local win_col = {}  -- stable id -> column id
local boxes   = {}  -- stable id -> box it was last placed in
local pending_focus = nil  -- window the layout just asked Hyprland to focus
-- column id -> { ws, pos (sort key, left to right), width (fraction of the screen),
--   fixed (resized by hand) / held (kept at its shown width when a column opened),
--   shown (width on screen), inner, wins = {ids, in order}, seen (focus tick),
--   focus_win, main_win, plus the inner layouts' state: tree, hint, hint_dir,
--   master_ratio, weights, center_size, cards }
local cols    = {}
local locked  = {}  -- workspace key -> locked column id
local views   = {}  -- workspace key -> { vx, fcol, fleft, fwidth }
local next_id, tick = 1, 0

---------------------------------------------------------------------------
-- Saved state (cfg.state_file), so a config reload puts windows back
---------------------------------------------------------------------------

local SAVED = { "ws", "pos", "width", "fixed", "inner", "wins", "tree",
                "master_ratio", "weights", "center_size", "focus_win", "main_win" }
-- From the file and not restored yet: a workspace's columns are restored the
-- first time it is laid out after the reload.
local saved = { cols = {}, win = {}, locked = {}, views = {} }

local function serialize(v, out)
  local t = type(v)
  if t == "number" then
    out[#out + 1] = (v ~= v or v == math.huge or v == -math.huge) and "0" or string.format("%.17g", v)
  elseif t == "string" then
    out[#out + 1] = string.format("%q", v)
  elseif t == "boolean" then
    out[#out + 1] = tostring(v)
  elseif t == "table" then
    local keys = {}
    for k in pairs(v) do
      if type(k) == "number" or type(k) == "string" then keys[#keys + 1] = k end
    end
    table.sort(keys, function(a, b)
      if type(a) == type(b) then return a < b end
      return type(a) == "number"
    end)
    out[#out + 1] = "{"
    for _, k in ipairs(keys) do
      out[#out + 1] = "["; serialize(k, out); out[#out + 1] = "]="
      serialize(v[k], out); out[#out + 1] = ","
    end
    out[#out + 1] = "}"
  else
    out[#out + 1] = "nil"
  end
end

local function read_state()
  if not cfg.state_file then return end
  local fh = io.open(cfg.state_file, "r")
  if not fh then return end
  local text = fh:read("*a")
  fh:close()
  local fn
  if setfenv then
    fn = loadstring(text)
    if fn then setfenv(fn, {}) end
  else
    fn = load(text, "=state", "t", {})
  end
  if not fn then return end
  local ok, st = pcall(fn)
  if not ok or type(st) ~= "table" or st.instance ~= cfg.instance or type(st.cols) ~= "table" then
    return
  end
  for cid, c in pairs(st.cols) do
    if type(cid) == "number" and type(c) == "table" and type(c.wins) == "table" and c.ws then
      saved.cols[cid] = c
      for _, id in ipairs(c.wins) do saved.win[id] = cid end
      if cid >= next_id then next_id = cid + 1 end
    end
  end
  if type(st.locked) == "table" then
    for wk, cid in pairs(st.locked) do saved.locked[wk] = cid end
  end
  if type(st.views) == "table" then
    for wk, vx in pairs(st.views) do saved.views[wk] = tonumber(vx) end
  end
end
read_state()

local save_pending, last_saved = false, nil

local function write_state()
  save_pending = false
  if not cfg.state_file then return end
  local out_cols, lk, vw = {}, {}, {}
  for cid, c in pairs(saved.cols) do out_cols[cid] = c end
  for cid, c in pairs(cols) do
    local s = {}
    for _, f in ipairs(SAVED) do s[f] = c[f] end
    out_cols[cid] = s
  end
  for wk, cid in pairs(saved.locked) do lk[wk] = cid end
  for wk, cid in pairs(locked) do lk[wk] = cid end
  for wk, vx in pairs(saved.views) do vw[wk] = vx end
  for wk, v in pairs(views) do vw[wk] = v.vx end
  local out = { "return " }
  serialize({ instance = cfg.instance, cols = out_cols, locked = lk, views = vw }, out)
  local text = table.concat(out) .. "\n"
  if text == last_saved then return end
  local tmp = cfg.state_file .. ".tmp"
  local fh = io.open(tmp, "w")
  if not fh then return end
  fh:write(text)
  fh:close()
  os.rename(tmp, cfg.state_file)
  last_saved = text
end

local function field(obj, name)
  if obj == nil then return nil end
  local ok, v = pcall(function() return obj[name] end)
  if ok then return v end
  return nil
end

local function notify(text)
  if hl.notification and hl.notification.create then
    pcall(hl.notification.create, { text = text, timeout = 1500 })
  end
end

-- Run fn on the next loop iteration, outside any layout callback, so a
-- dispatch from here can't re-enter the layout while it is running.
local function later(fn)
  if hl.timer then
    hl.timer(fn, { timeout = 1, type = "oneshot" })
  else
    fn()
  end
end

local function schedule_save()
  if cfg.state_file and not save_pending then
    save_pending = true
    later(write_state)
  end
end

-- Stable ids behind a target window: the window and every member of its group.
local function ids_of(w)
  local ids, seen = {}, {}
  local function add(x)
    local id = field(x, "stable_id")
    if id and not seen[id] then seen[id] = true; ids[#ids + 1] = id end
  end
  if not w then return ids end
  add(w)
  local g = field(w, "group")
  local m = g and field(g, "members")
  if m ~= nil then
    if field(m, "stable_id") then add(m)
    elseif type(m) == "table" then for _, mw in ipairs(m) do add(mw) end end
  end
  return ids
end

local function index_of(list, v)
  for i, x in ipairs(list) do if x == v then return i end end
  return nil
end

local function ws_key(ctx)
  for _, t in ipairs(ctx.targets) do
    local ws = field(t.window, "workspace")
    local id = ws and field(ws, "id")
    if id ~= nil then return tostring(id) end
  end
  return "?"
end

-- Column `id` on workspace wk at sort position pos, with default settings
-- unless `from` (saved state) has its own.
local function make_col(id, wk, pos, from)
  from = from or {}
  cols[id] = { ws = wk, pos = tonumber(from.pos) or pos,
               width = tonumber(from.width) or cfg.col_width, fixed = from.fixed and true or nil,
               inner = INNER[from.inner] and from.inner or cfg.default_inner,
               wins = {}, seen = 0, focus_win = from.focus_win,
               master_ratio = tonumber(from.master_ratio), center_size = from.center_size,
               weights = type(from.weights) == "table" and from.weights or nil }
  if id >= next_id then next_id = id + 1 end
  return id
end

local function new_col(wk, pos)
  -- A new column doesn't squeeze the others: columns stretched to fill spare
  -- room keep the width they have on screen now.
  -- (Held, not fixed: a column left alone again fills the screen, unlike one
  -- resized by hand.)
  for _, col in pairs(cols) do
    if col.ws == wk and not col.fixed and not col.held and col.shown then
      col.width, col.held = col.shown, true
    end
  end
  local id = next_id
  next_id = next_id + 1
  return make_col(id, wk, pos)
end

local function touch(cid, wid)
  tick = tick + 1
  cols[cid].seen = tick
  if wid then cols[cid].focus_win = wid end
end

local function active_id()
  return field(hl.get_active_window(), "stable_id")
end

-- Static tags on a window, as a set (dynamic tags end in "*" and are skipped).
local function tags_of(w)
  local set = {}
  local t = field(w, "tags")
  if type(t) == "table" then
    for _, v in ipairs(t) do
      v = tostring(v)
      if v:sub(-1) ~= "*" then set[v] = true end
    end
  elseif type(t) == "string" then
    for v in t:gmatch("[^%s,]+") do
      if v:sub(-1) ~= "*" then set[v] = true end
    end
  end
  return set
end

-- The column id stored in a window's colid_<n> tag, if any.
local function tagged_col(tags)
  for tag in pairs(tags) do
    local n = tag:match("^" .. cfg.tag_col .. "(%d+)$")
    if n then return tonumber(n) end
  end
  return nil
end

local applied = {}   -- stable id -> { focus, locked, bg, framed, col } tags currently set
local closing = 0                      -- close animations in progress (see close_hold)
local ghosts = {}                      -- closed windows still animating: id -> true
local lowered = {}                     -- center main windows kept at the bottom, by id
local last_ffm = false  -- was the latest focus change from focus-follows-mouse?

-- First time this Lua session sees a window: remember which of our tags it
-- already has (e.g. from before a config reload).
local function note_tags(id, tags)
  if applied[id] then return end
  applied[id] = { focus = tags[cfg.tag_focus] or false,
                  locked = tags[cfg.tag_locked] or false,
                  bg = tags[cfg.tag_bg] or false,
                  framed = tags[cfg.tag_framed] or false,
                  col = tagged_col(tags) }
end

---------------------------------------------------------------------------
-- Build: sort this workspace's targets into columns.
-- Returns a list of { id, ts = {targets in order}, keys = {stable id per target} }
-- sorted left to right, and the index of the focused column in it.
---------------------------------------------------------------------------

local function sorted_cols(wk)
  local list = {}
  for cid, c in pairs(cols) do
    if c.ws == wk then list[#list + 1] = cid end
  end
  table.sort(list, function(a, b) return cols[a].pos < cols[b].pos end)
  return list
end

local function focused_index(list)
  local best, bi = nil, 1
  for i, cid in ipairs(list) do
    local s = cols[cid].seen
    if not best or s > best then best, bi = s, i end
  end
  return bi
end

local function build(ctx)
  local wk = ws_key(ctx)
  -- Until Hyprland has focused the window we asked for, treat it as active, so
  -- the relayout right after a focus message already scrolls it into view
  -- (Hyprland warps the cursor to it; if it were still off screen, the cursor
  -- would land on the next monitor).
  local aid = pending_focus or active_id()
  local per = {}          -- column id -> { {t, key} ... }
  local fresh = {}        -- targets without a column on this workspace
  local alive = {}        -- stable ids present now

  for _, t in ipairs(ctx.targets) do
    local ids = ids_of(t.window)
    local tags = tags_of(t.window)
    for _, id in ipairs(ids) do alive[id] = true; note_tags(id, tags) end
    local cid, key
    for _, id in ipairs(ids) do
      local c = win_col[id] and cols[win_col[id]]
      if c and c.ws == wk then cid = win_col[id]; break end
    end
    if cid then
      for _, id in ipairs(ids) do
        win_col[id] = cid                         -- keep tabs together
        if not key and index_of(cols[cid].wins, id) then key = id end
      end
      key = key or ids[1]
      if key and not index_of(cols[cid].wins, key) then
        table.insert(cols[cid].wins, key)
      end
      per[cid] = per[cid] or {}
      table.insert(per[cid], { t = t, key = key })
    else
      fresh[#fresh + 1] = { t = t, ids = ids, tags = tags }
    end
  end

  -- Closed windows whose close animation is still playing keep their place,
  -- so the neighbours don't slide in underneath it (see close_hold).
  for id in pairs(ghosts) do
    local cid = win_col[id]
    local c = cid and cols[cid]
    if c and c.ws == wk and not alive[id] and index_of(c.wins, id) then
      alive[id] = true
      per[cid] = per[cid] or {}
      table.insert(per[cid], { t = { index = -1, place = function() end }, key = id })
    end
  end

  -- Hyprland doesn't run the layout for a workspace with no tiled windows, so
  -- windows that left an emptied workspace are only noticed now. Drop them
  -- (and columns, and a lock, they leave empty) before placing new windows,
  -- so a new window can't land in a stale column.
  for cid, c in pairs(cols) do
    if c.ws == wk then
      local keep = {}
      for _, id in ipairs(c.wins) do if alive[id] then keep[#keep + 1] = id end end
      c.wins = keep
      if #keep == 0 then
        cols[cid] = nil
        if locked[wk] == cid then locked[wk] = nil end
      end
    end
  end

  -- A tiled window that was dragged comes back here (Hyprland floats it for
  -- the drag). If it was dropped well away from where it was and the cursor
  -- is over another window, it joins that window's column: above it if
  -- dropped on its top half, below if on its bottom half.
  local function dropped_on(f)
    local key = f.ids[1]
    local was = key and boxes[key]
    local at = field(f.t.window, "at")
    if not (was and at and hl.get_cursor_pos) then return nil end
    if math.abs(field(at, "x") - was.x) + math.abs(field(at, "y") - was.y) < 40 then return nil end
    local ok, cur = pcall(hl.get_cursor_pos)
    if not ok or not cur then return nil end
    local cx, cy = field(cur, "x"), field(cur, "y")
    for k, b in pairs(boxes) do
      local cid = win_col[k]
      if k ~= key and cid and cols[cid] and cols[cid].ws == wk and index_of(cols[cid].wins, k)
         and cx >= b.x and cx < b.x + b.w and cy >= b.y and cy < b.y + b.h then
        return cid, k, (cy < b.y + b.h / 2) and "above" or "below"
      end
    end
  end

  -- Where a new window goes: back into its column from before a reload (from
  -- the state file, else its colid tag), else into the locked column, else a
  -- new column after the focused one. Returns the column and the window's key.
  local function column_for(f)
    for _, id in ipairs(f.ids) do
      local scid = saved.win[id]
      local s = scid and saved.cols[scid]
      if s and s.ws == wk and (not cols[scid] or cols[scid].from_saved) then
        if not cols[scid] then
          make_col(scid, wk, 1000 + (f.t.index or 0), s)
          cols[scid].from_saved = s
        end
        return scid, id
      end
    end
    local tagged = tagged_col(f.tags)
    if tagged and (not cols[tagged] or cols[tagged].ws == wk) then
      if not cols[tagged] then make_col(tagged, wk, 1000 + (f.t.index or 0)) end
      if f.tags[cfg.tag_locked] and not locked[wk] then locked[wk] = tagged end
      return tagged
    end
    if locked[wk] and cols[locked[wk]] then return locked[wk] end
    local list = sorted_cols(wk)
    local pos = 1
    if #list > 0 then
      local fi = focused_index(list)
      local after = cols[list[fi]].pos
      local nxt = list[fi + 1] and cols[list[fi + 1]].pos
      pos = nxt and (after + nxt) / 2 or after + 1
    end
    return new_col(wk, pos)
  end

  local function add(cid, f, key)
    for _, id in ipairs(f.ids) do win_col[id] = cid end
    per[cid] = per[cid] or {}
    table.insert(per[cid], { t = f.t, key = key })
    touch(cid, key)
  end

  for _, f in ipairs(fresh) do
    local dcid, onto, dir = dropped_on(f)
    if dcid then
      local c = cols[dcid]
      local key = f.ids[1]
      local at = index_of(c.wins, onto)
      table.insert(c.wins, (dir == "above") and at or at + 1, key)
      c.hint = c.hint or {}; c.hint[key] = onto
      c.hint_dir = c.hint_dir or {}; c.hint_dir[key] = dir
      add(dcid, f, key)
    else
      local cid, key = column_for(f)
      local c = cols[cid]
      key = key or f.ids[1] or ("anon" .. tostring(f.t.index))
      if c.from_saved then
        -- back into its saved place among the windows restored so far
        local rank = {}
        for i, k in ipairs(c.from_saved.wins) do rank[k] = i end
        local r, at = rank[key] or math.huge, #c.wins + 1
        for i, k in ipairs(c.wins) do
          if (rank[k] or math.huge) > r then at = i; break end
        end
        table.insert(c.wins, at, key)
      else
        c.hint = c.hint or {}
        c.hint[key] = c.focus_win          -- dwindle splits the window focused before it
        -- insert after the column's focused window
        local at = c.focus_win and index_of(c.wins, c.focus_win)
        table.insert(c.wins, at and at + 1 or #c.wins + 1, key)
      end
      add(cid, f, key)
    end
  end

  -- Columns restored from the state file: take the saved dwindle tree when
  -- the same windows came back. The rest of the saved state for this
  -- workspace is used up (its windows didn't come back).
  for _, c in pairs(cols) do
    local s = c.ws == wk and c.from_saved
    if s then
      if type(s.tree) == "table" then
        local leaves = tree_leaves(s.tree)
        local same = #leaves == #c.wins
        local set = {}
        for _, k in ipairs(c.wins) do set[k] = true end
        for _, k in ipairs(leaves) do if not set[k] then same = false end end
        if same then c.tree = s.tree end
      end
      -- touch() made the last window restored the focused one; put back the saved ones
      if index_of(c.wins, s.focus_win) then c.focus_win = s.focus_win end
      if index_of(c.wins, s.main_win) then c.main_win = s.main_win end
      c.from_saved = nil
    end
  end
  for scid, s in pairs(saved.cols) do
    if s.ws == wk then saved.cols[scid] = nil end
  end
  for id, scid in pairs(saved.win) do
    if not saved.cols[scid] then saved.win[id] = nil end
  end
  if saved.views[wk] then
    -- where the view was scrolled to (recalculate still scrolls the focused column into view)
    if not views[wk] then views[wk] = { vx = saved.views[wk] } end
    saved.views[wk] = nil
  end
  local slock = saved.locked[wk]
  if slock then
    if not locked[wk] and cols[slock] and cols[slock].ws == wk then locked[wk] = slock end
    saved.locked[wk] = nil
  end

  -- Drop windows that left, and columns that became empty.
  local present = {}
  for _, entries in pairs(per) do
    for _, e in ipairs(entries) do present[e.key] = true end
  end
  for wid, cid in pairs(win_col) do
    if not cols[cid] or (cols[cid].ws == wk and not alive[wid]) then win_col[wid] = nil end
  end
  for cid, c in pairs(cols) do
    if c.ws == wk then
      local keep = {}
      for _, id in ipairs(c.wins) do
        if present[id] then keep[#keep + 1] = id end
      end
      c.wins = keep
      if #keep == 0 or not per[cid] then
        cols[cid] = nil
        if locked[wk] == cid then locked[wk] = nil end
      else
        if c.focus_win and not index_of(keep, c.focus_win) then c.focus_win = keep[1] end
        -- per-window settings of windows that left
        for _, k in ipairs(tree_leaves(c.tree)) do
          if not present[k] then tree_remove(c, k) end
        end
        for _, name in ipairs({ "weights", "hint", "hint_dir" }) do
          for k in pairs(c[name] or {}) do
            if not present[k] then c[name][k] = nil end
          end
        end
      end
    end
  end

  -- The active window's column is the focused one.
  if aid and win_col[aid] and cols[win_col[aid]] and cols[win_col[aid]].ws == wk then
    local cid = win_col[aid]
    local key = index_of(cols[cid].wins, aid) and aid or cols[cid].focus_win
    if cols[cid].seen ~= tick or cols[cid].focus_win ~= key then touch(cid, key) end -- only bump when it changed
    if not last_ffm then cols[cid].main_win = key end
  end

  local list, order = {}, {}
  for _, cid in ipairs(sorted_cols(wk)) do
    local c = cols[cid]
    local entries = per[cid] or {}
    table.sort(entries, function(a, b)
      return (index_of(c.wins, a.key) or 1e9) < (index_of(c.wins, b.key) or 1e9)
    end)
    local ts, keys = {}, {}
    for i, e in ipairs(entries) do ts[i] = e.t; keys[i] = e.key end
    list[#list + 1] = { id = cid, ts = ts, keys = keys }
    order[#order + 1] = cid
  end
  return wk, list, (#list > 0) and focused_index(order) or nil
end

---------------------------------------------------------------------------
-- Border tags (applied from a timer, outside the layout callback)
---------------------------------------------------------------------------

local wanted  = {}   -- workspace key -> { [stable id] = { focus, locked, bg, framed, col } }
local pending = false

local function flush_tags()
  pending = false
  local want = {}
  for _, m in pairs(wanted) do
    for id, s in pairs(m) do want[id] = s end
  end
  local function set(id, tag, on)
    pcall(hl.dispatch, hl.dsp.window.tag({ tag = (on and "+" or "-") .. tag,
                                            window = "stableid:" .. id }))
  end
  for id, s in pairs(want) do
    local a = applied[id] or {}
    if a.focus ~= s.focus then set(id, cfg.tag_focus, s.focus) end
    if a.locked ~= s.locked then set(id, cfg.tag_locked, s.locked) end
    if a.bg ~= s.bg then set(id, cfg.tag_bg, s.bg) end
    if a.framed ~= s.framed then set(id, cfg.tag_framed, s.framed) end
    if a.col ~= s.col then
      if a.col then set(id, cfg.tag_col .. a.col, false) end
      set(id, cfg.tag_col .. s.col, true)
    end
    applied[id] = { focus = s.focus, locked = s.locked, bg = s.bg, framed = s.framed, col = s.col }
  end
  for id, a in pairs(applied) do
    if not want[id] and not win_col[id] then
      applied[id] = nil   -- window is gone; nothing to untag
    end
  end
end

local function schedule_tags(wk, focused_col)
  local m = {}
  for wid, cid in pairs(win_col) do
    if cols[cid] and cols[cid].ws == wk and not ghosts[wid] then
      local bg = cols[cid].bg
      m[wid] = { focus = (cid == focused_col), locked = (cid == locked[wk]),
                 bg = (bg ~= nil and bg[wid] == true), framed = cols[cid].framed == true, col = cid }
    end
  end
  wanted[wk] = m
  -- A window is only on one workspace: drop it from the others' plans (a
  -- workspace emptied by a move isn't recalculated, so its plan goes stale).
  for other, om in pairs(wanted) do
    if other ~= wk then
      for wid in pairs(m) do om[wid] = nil end
      if next(om) == nil then wanted[other] = nil end
    end
  end
  if not pending then
    pending = true
    later(flush_tags)
  end
end

---------------------------------------------------------------------------
-- Geometry and scrolling
---------------------------------------------------------------------------

-- Columns that were never resized stretch to fill spare room; resized
-- (fixed) columns keep the width they were given.
local function geometry(list, aw)
  if #list == 1 then cols[list[1].id].held = nil end
  local fixed, auto = 0, 0
  for _, c in ipairs(list) do
    local col = cols[c.id]
    if col.fixed or col.held then fixed = fixed + col.width * aw else auto = auto + col.width * aw end
  end
  local scale = 1
  if auto > 0 and fixed + auto < aw then scale = (aw - fixed) / auto end
  local left, width, x = {}, {}, 0
  for i, c in ipairs(list) do
    local col = cols[c.id]
    left[i] = x
    width[i] = col.width * aw * ((col.fixed or col.held) and 1 or scale)
    col.shown = width[i] / aw
    x = x + width[i]
  end
  return left, width, x
end

local function clamp(vx, content, aw)
  return math.max(0, math.min(vx, math.max(0, content - aw)))
end

-- Scroll as little as possible to show the column at (left, width).
local function into_view(vx, left, width, aw)
  if width >= aw or left < vx then return left end
  if left + width > vx + aw then return left + width - aw end
  return vx
end

---------------------------------------------------------------------------
-- Column frames for the overlay
---------------------------------------------------------------------------

local frame_geo = {}   -- workspace key -> { {x, y, w, h, state} ... } in global coords
local export_pending = false

local function json_str(v)
  return '"' .. tostring(v):gsub('[%c"\\]', function(ch)
    return string.format("\\u%04x", ch:byte())
  end) .. '"'
end

local function num(v)
  return string.format("%.1f", tonumber(v) or 0)
end

-- Tiled windows on workspace `id`, or nil if the windows can't be listed.
local function tiled_count(id)
  local ok, wins = pcall(hl.get_windows)
  if not ok or type(wins) ~= "table" then return nil end
  local n = 0
  for _, w in ipairs(wins) do
    local ws = field(w, "workspace")
    if ws and field(ws, "id") == id and not field(w, "floating") and field(w, "mapped") ~= false then
      n = n + 1
    end
  end
  return n
end

-- Write the frames that are visible right now: for each monitor, the columns
-- of its active workspace, or of its special workspace while one is open.
-- Hyprland doesn't run the layout once a workspace has no tiled windows left,
-- so an emptied workspace's frames are dropped here.
local function export_frames()
  export_pending = false
  if not cfg.frames then return end
  local ok, mons = pcall(hl.get_monitors)
  if not ok or type(mons) ~= "table" then return end
  local out = {}
  for _, m in ipairs(mons) do
    local mx, my = tonumber(field(m, "x")) or 0, tonumber(field(m, "y")) or 0
    -- An open special workspace covers the regular one: show its frames
    -- instead, with the overlay above windows ("top"). Its windows sit over
    -- the regular workspace's, which would hide a "bottom" overlay. The frames
    -- only run through the gaps, so they don't cover any window.
    local special = field(m, "active_special_workspace")
    local ws = special or field(m, "active_workspace")
    local id = ws and field(ws, "id")
    local rects = {}
    if id ~= nil and tiled_count(id) == 0 then frame_geo[tostring(id)] = nil end
    if id ~= nil then
      for _, f in ipairs(frame_geo[tostring(id)] or {}) do
        rects[#rects + 1] = string.format('{"x":%s,"y":%s,"w":%s,"h":%s,"state":%s}',
          num(f.x - mx), num(f.y - my), num(f.w), num(f.h), json_str(f.state))
      end
    end
    out[#out + 1] = string.format('{"name":%s,"x":%s,"y":%s,"layer":%s,"frames":[%s]}',
      json_str(field(m, "name") or ""), num(mx), num(my), json_str(special and "top" or "bottom"),
      table.concat(rects, ","))
  end
  local tmp = cfg.frame_file .. ".tmp"
  local f = io.open(tmp, "w")
  if not f then return end
  f:write('{"monitors":[' .. table.concat(out, ",") .. ']}\n')
  f:close()
  os.rename(tmp, cfg.frame_file)
end

local function schedule_export()
  if cfg.frames and not export_pending then
    export_pending = true
    later(export_frames)
  end
end

local function recalculate(ctx)
  if #ctx.targets == 0 then return end
  local wk, list, fi = build(ctx)
  if #list == 0 then return end
  local a = ctx.area
  local left, width, content = geometry(list, a.w)

  local st = views[wk]
  if not st then st = { vx = 0 }; views[wk] = st end
  local cur = list[fi]
  local vx = st.vx
  -- Hovering into another column focuses it but leaves the view where it is;
  -- keyboard focus, clicks and new windows still scroll it on screen.
  local hovered = last_ffm and not pending_focus and st.fcol ~= nil and st.fcol ~= cur.id
  -- While a window's close animation plays, scrolling the view would hand the
  -- sliding neighbours a new goal mid-move, and HyprWindowShade then drops the
  -- timing it gave them. Hold the view; catch up when the animation is over.
  local held = closing > 0
  local changed = st.fcol ~= cur.id or st.fleft ~= left[fi] or st.fwidth ~= width[fi]
  if cfg.follow_focus then
    if held or (hovered and not cfg.scroll_on_hover) then
      st.unscrolled = true             -- catch up at the next non-mouse focus
    elseif changed or (st.unscrolled and not last_ffm) then
      vx = into_view(vx, left[fi], width[fi], a.w)
      st.unscrolled = false
    end
  end
  st.fcol, st.fleft, st.fwidth = cur.id, left[fi], width[fi]
  st.vx = clamp(vx, content, a.w)

  local frames = {}
  for i, c in ipairs(list) do
    local col = cols[c.id]
    local box = { x = a.x + left[i] - st.vx, y = a.y, w = width[i], h = a.h }
    col.framed = cfg.frames and (#c.ts > 1 or c.id == locked[wk])
    if col.framed then
      local half = cfg.frame_padding / 2
      frames[#frames + 1] = {
        x = box.x + half, y = box.y + half, w = box.w - 2 * half, h = box.h - 2 * half,
        state = (c.id == locked[wk]) and "locked" or ((i == fi) and "focus" or "normal"),
      }
      local p = cfg.frame_padding
      box = { x = box.x + p, y = box.y + p, w = box.w - 2 * p, h = box.h - 2 * p }
    end
    col.box, col.area = box, { w = a.w, h = a.h }
    local focus = index_of(c.keys, col.main_win) or index_of(c.keys, col.focus_win) or 1
    local name = inner_of(col)
    local placed_ts = {}
    for j, t in ipairs(c.ts) do
      local key = c.keys[j]
      placed_ts[j] = { window = t.window, index = t.index, place = function(_, b)
        boxes[key] = { x = b.x, y = b.y, w = b.w, h = b.h }
        t:place(b)
      end }
    end
    INNER[name](placed_ts, box, focus, col, c.keys)
    col.bg = nil
    if INNER_OPTS[name].on_top and #c.ts > 1 then
      col.bg = {}
      for j, k in ipairs(c.keys) do
        if j ~= focus then col.bg[k] = true end
      end
      -- Hyprland draws the focused window last, but sends mouse input to the
      -- lowest of overlapping tiled windows. So while the main window is
      -- focused, keep it at the bottom: still drawn on top, and it gets the
      -- scroll and clicks over the background windows. When focus is
      -- elsewhere, raise it so the background windows don't cover it.
      local id = c.keys[focus]
      local aid = pending_focus or active_id()
      local mode = (id == aid) and "bottom" or "top"
      -- the mouse wandering onto a background window doesn't change anything
      if last_ffm and col.bg[aid] and col.raised_mode then mode = col.raised_mode end
      -- cards behind it (center layout), farthest first, so nearer ones are drawn over them
      local order = {}
      for _, cd in ipairs(col.cards or {}) do order[#order + 1] = cd.key end
      local sig = table.concat(order, ",")
      if id and (col.raised ~= id or col.raised_n ~= #c.ts or col.raised_mode ~= mode or col.raised_cards ~= sig) then
        local restack = col.raised_cards ~= sig or col.raised ~= id
        col.raised, col.raised_n, col.raised_mode, col.raised_cards = id, #c.ts, mode, sig
        lowered[id] = (mode == "bottom") and col or nil
        later(function()
          if restack then
            for _, k in ipairs(order) do
              pcall(hl.dispatch, hl.dsp.window.alter_zorder({ mode = "top", window = "stableid:" .. k }))
            end
          end
          pcall(hl.dispatch, hl.dsp.window.alter_zorder({ mode = mode, window = "stableid:" .. id }))
        end)
      end
    else
      if col.raised then lowered[col.raised] = nil end
      col.raised, col.raised_mode, col.raised_cards = nil, nil, nil
    end
  end

  schedule_tags(wk, cur.id)
  frame_geo[wk] = frames
  schedule_export()
end

---------------------------------------------------------------------------
-- Layout messages
---------------------------------------------------------------------------

local function focus_window(id)
  if id then
    pending_focus = id
    later(function()
      pcall(hl.dispatch, hl.dsp.focus({ window = "stableid:" .. id }))
      if pending_focus == id then pending_focus = nil end
    end)
  end
end

-- The nearest window in direction l/r/u/d from `from` inside the column, by
-- where they were last placed; nil if there is none.
local function neighbour_in_col(col, from, dir)
  local a = boxes[from]
  if not a then return nil end
  local best, bestd
  for _, k in ipairs(col.wins) do
    local b = boxes[k]
    if k ~= from and b then
      local overlap_y = b.y < a.y + a.h - 1 and b.y + b.h > a.y + 1
      local overlap_x = b.x < a.x + a.w - 1 and b.x + b.w > a.x + 1
      local ok, d
      if dir == "r" then ok, d = overlap_y and b.x >= a.x + a.w - 1, b.x - (a.x + a.w)
      elseif dir == "l" then ok, d = overlap_y and b.x + b.w <= a.x + 1, a.x - (b.x + b.w)
      elseif dir == "d" then ok, d = overlap_x and b.y >= a.y + a.h - 1, b.y - (a.y + a.h)
      else ok, d = overlap_x and b.y + b.h <= a.y + 1, a.y - (b.y + b.h) end
      if ok and (not bestd or d < bestd) then best, bestd = k, d end
    end
  end
  return best
end

local function layout_msg(ctx, msg)
  local wk, list, fi = build(ctx)
  if #list == 0 then return true end
  local cur = list[fi]
  local col = cols[cur.id]
  local aid = active_id()
  local pos_in = index_of(col.wins, aid) or index_of(col.wins, col.focus_win) or 1
  local is_locked = locked[wk] == cur.id
  local cmd, arg = msg:match("^(%S+)%s*(.*)$")
  if not cmd then return "columns: empty layout message" end

  -- swap the focused column with its neighbour d (-1 left, 1 right)
  local function swap_col(d)
    local nb = list[fi + d]
    if nb then col.pos, cols[nb.id].pos = cols[nb.id].pos, col.pos end
  end

  -- step inside the focused column (wraps around)
  local function step_in_col(d)
    local n = #col.wins
    if n < 2 then return nil end
    return (pos_in - 1 + d) % n + 1
  end

  if cmd == "refresh" then
    return true

  elseif cmd == "focus" then
    local d = (arg == "l" or arg == "u") and -1 or 1
    local name = inner_of(col)
    local near = (not INNER_OPTS[name].on_top) and neighbour_in_col(col, col.wins[pos_in], arg) or nil
    if near then
      touch(cur.id, near)
      focus_window(near)
    elseif is_locked or arg == "u" or arg == "d" then
      local j = step_in_col(d)
      if j then touch(cur.id, col.wins[j]); focus_window(col.wins[j]) end
    else
      local nb = list[fi + d]
      if nb then
        local c = cols[nb.id]
        local id = c.focus_win or c.wins[1]
        touch(nb.id, id)
        focus_window(id)
      end
    end
    return true

  elseif cmd == "focuscol" then
    local nb = list[fi + ((arg == "l") and -1 or 1)]
    if nb then
      if is_locked then locked[wk] = nb.id end
      local c = cols[nb.id]
      local id = c.focus_win or c.wins[1]
      touch(nb.id, id)
      focus_window(id)
    end
    return true

  elseif cmd == "move" then
    local d = (arg == "l" or arg == "u") and -1 or 1
    if is_locked or arg == "u" or arg == "d" then
      if not aid or win_col[aid] ~= cur.id then return true end
      local j = step_in_col(d)
      if j then
        tree_swap(col, col.wins[pos_in], col.wins[j])
        col.wins[pos_in], col.wins[j] = col.wins[j], col.wins[pos_in]
      end
      return true
    end
    -- unlocked: move the whole column
    swap_col(d)
    return true

  elseif cmd == "movewin" then
    if not aid or win_col[aid] ~= cur.id then return true end
    local d = (arg == "l") and -1 or 1
    local key = col.wins[pos_in]
    -- into the neighbouring column, or a new column past the end
    local target
    local nb = list[fi + d]
    if nb then
      target = nb.id
    elseif #col.wins > 1 then
      target = new_col(wk, col.pos + d)
    else
      return true  -- already alone at the edge
    end
    table.remove(col.wins, pos_in)
    table.insert(cols[target].wins, key)
    cols[target].hint = cols[target].hint or {}
    cols[target].hint[key] = cols[target].focus_win
    for _, id in ipairs(ids_of(hl.get_active_window())) do win_col[id] = target end
    touch(target, key)
    return true

  elseif cmd == "expel" or cmd == "promote" then
    if not aid or #col.wins < 2 then return true end
    local key = col.wins[pos_in]
    local nxt = list[fi + 1] and cols[list[fi + 1].id].pos
    local cid = new_col(wk, nxt and (col.pos + nxt) / 2 or col.pos + 1)
    table.remove(col.wins, pos_in)
    table.insert(cols[cid].wins, key)
    for _, id in ipairs(ids_of(hl.get_active_window())) do win_col[id] = cid end
    touch(cid, key)
    return true

  elseif cmd == "master" then
    -- the focused window becomes the column's first, i.e. the master
    if not aid or pos_in == 1 then return true end
    local key = table.remove(col.wins, pos_in)
    table.insert(col.wins, 1, key)
    return true

  elseif cmd == "swapcol" then
    swap_col((arg == "l") and -1 or 1)
    return true

  elseif cmd == "colresize" then
    if arg == "+conf" or arg == "-conf" then
      local step = (arg == "+conf") and 1 or -1
      local idx = 0
      for i, w in ipairs(cfg.presets) do
        if math.abs(w - col.width) < 0.01 then idx = i end
      end
      if idx == 0 then idx = (step == 1) and 1 or #cfg.presets
      else idx = (idx - 1 + step) % #cfg.presets + 1 end
      col.width = cfg.presets[idx]
    else
      local n = tonumber(arg)
      if not n then return "columns: colresize expects a number, +conf or -conf" end
      local first = arg:sub(1, 1)
      col.width = (first == "+" or first == "-") and col.width + n or n
    end
    col.width = math.max(0.1, math.min(1, col.width))
    col.fixed = true
    return true

  elseif cmd == "resize" then
    local dx, dy = arg:match("^(%S+)%s+(%S+)$")
    dx, dy = tonumber(dx), tonumber(dy)
    if not dx or not dy then return "columns: resize expects <dx> <dy>, e.g. resize 0.05 0" end
    local key = col.wins[pos_in]
    local box, area = col.box, col.area
    if not key or not box then return true end
    local function ratio(r) return math.max(0.1, math.min(0.9, r)) end
    local moved_x, moved_y = dx == 0, dy == 0
    local name = inner_of(col)
    if #col.wins > 1 and name == "dwindle" and col.tree then
      -- the nearest split of each direction above the window
      local path = tree_path(col.tree, key, box) or {}
      for i = #path, 1, -1 do
        local p = path[i]
        local side = p.node.side
        local d = side and dx or dy
        if not (side and moved_x or (not side) and moved_y) then
          local step = d * (side and area.w / p.box.w or area.h / p.box.h)
          p.node.ratio = ratio(p.node.ratio + (p.in_a and step or -step))
          if side then moved_x = true else moved_y = true end
        end
      end
    elseif #col.wins > 1 and name == "master" then
      local wide = box.w >= box.h
      local along = wide and dx or dy          -- across the master/stack line
      local across = wide and dy or dx         -- along the stack
      local len = wide and box.w or box.h
      if along ~= 0 then
        local step = along * (wide and area.w or area.h) / len
        local r = col.master_ratio or cfg.master_ratio
        col.master_ratio = ratio(r + ((pos_in == 1) and step or -step))
      end
      local stack_moved = across == 0
      if pos_in > 1 and #col.wins > 2 and across ~= 0 then
        local ws, sum = stack_weights(col, col.wins)
        local share = ws[pos_in] / sum
        local slen = wide and box.h or box.w
        local new = ratio(share + across * (wide and area.h or area.w) / slen)
        col.weights = col.weights or {}
        col.weights[key] = new * (sum - ws[pos_in]) / (1 - new)
        stack_moved = true
      end
      if wide then moved_x, moved_y = true, stack_moved else moved_x, moved_y = stack_moved, true end
    elseif #col.wins > 1 and name == "center" and dx ~= 0 then
      local size = col.center_size or cfg.center_size
      size = type(size) == "table" and size[1] or size
      -- start from the width it has on screen (the margins may cap it)
      size = math.min(size, (box.w - 2 * (cfg.center_margin or 0)) / box.w)
      col.center_size = math.max(0.2, math.min(1, size + dx * area.w / box.w))
      moved_x = true
    end
    if not moved_x then
      col.width = math.max(0.1, math.min(1, col.width + dx))
      col.fixed = true
    end
    return true

  elseif cmd == "lock" then
    if is_locked then
      locked[wk] = nil
      notify("Column unlocked")
    else
      locked[wk] = cur.id
      notify("Column locked")
    end
    return true

  elseif cmd == "unlock" then
    locked[wk] = nil
    return true

  elseif cmd == "inner" then
    if arg == "next" or arg == "prev" then
      local i = index_of(INNER_ORDER, col.inner) or 1
      i = (i - 1 + ((arg == "next") and 1 or -1)) % #INNER_ORDER + 1
      col.inner = INNER_ORDER[i]
    elseif INNER[arg] then
      col.inner = arg
    else
      return "columns: unknown inner layout '" .. tostring(arg) .. "'"
    end
    notify("Column layout: " .. col.inner)
    return true
  end

  return "columns: unknown layout message '" .. msg .. "'"
end

hl.layout.register("columns", {
  recalculate = function(ctx)
    recalculate(ctx)
    schedule_save()
  end,
  layout_msg = function(ctx, m)
    local r = layout_msg(ctx, m)
    schedule_save()
    return r
  end,
})

-- Re-export the frames when what's on screen changes without a relayout (a
-- workspace or monitor switch, a window leaving).
for _, ev in ipairs({ "workspace.active", "workspace.special_active", "workspace.move_to_monitor",
                     "workspace.removed", "monitor.added", "monitor.removed",
                     "window.close", "window.destroy", "window.move_to_workspace",
                     "window.update_state" }) do
  pcall(hl.on, ev, function() schedule_export() end)
end

-- Is the plugin that plays close animations loaded? (No way to ask: assume yes.)
local function shader_plugin_loaded()
  if not cfg.close_hold_plugin or not hl.get_loaded_plugins then return true end
  local ok, plugins = pcall(hl.get_loaded_plugins)
  if not ok or type(plugins) ~= "table" then return true end
  for _, p in ipairs(plugins) do
    if field(p, "name") == cfg.close_hold_plugin then return true end
  end
  return false
end

-- Hyprland doesn't ask Lua layouts where focus goes when a window closes: it
-- takes the next window in opening order, often in another column. When the
-- focused window closes and its column has others, focus the nearest of them.
local last_active = nil
local function refocus_in_column(id)
  local col = win_col[id] and cols[win_col[id]]
  local a = boxes[id]
  if not col or not a then return end
  local ax, ay = a.x + a.w / 2, a.y + a.h / 2
  local best, bestd
  for _, k in ipairs(col.wins) do
    local b = boxes[k]
    if k ~= id and b and not ghosts[k] then
      local d = (b.x + b.w / 2 - ax) ^ 2 + (b.y + b.h / 2 - ay) ^ 2
      if not bestd or d < bestd then best, bestd = k, d end
    end
  end
  if not best then return end
  col.focus_win, col.main_win = best, best
  focus_window(best)
end

hl.on("window.close", function(w)
  local id = field(w, "stable_id")
  if id ~= nil and id == last_active and not field(w, "floating")
     and field(field(w, "workspace"), "tiled_layout") == "lua:columns"
     and #ids_of(w) <= 1 then                     -- in a group, Hyprland focuses the next tab
    refocus_in_column(id)
  end
  -- (a window's last box outlives it leaving the tiled windows, for a drag)
  if id ~= nil then boxes[id] = nil end
  if (cfg.close_hold or 0) <= 0 or not hl.timer then return end
  if not shader_plugin_loaded() then return end   -- no animation to wait for
  if field(field(w, "workspace"), "tiled_layout") ~= "lua:columns" then return end
  if id ~= nil and not field(w, "floating") then ghosts[id] = true end
  closing = closing + 1
  hl.timer(function()
    if id ~= nil then ghosts[id] = nil end
    closing = math.max(0, closing - 1)
    if closing == 0 then last_ffm = false end  -- the catch-up scroll isn't a hover
    pcall(hl.dispatch, hl.dsp.layout("refresh"))  -- neighbours move in, view catches up
  end, { timeout = cfg.close_hold, type = "oneshot" })
end)

local refresh_pending = false
hl.on("window.active", function(w, reason)
  last_ffm = (math.floor(tonumber(reason) or 0) % 2) == 1
  last_active = field(w, "stable_id")
  -- A center-layout main window kept at the bottom is only drawn on top while
  -- it's focused. Focus can move to a workspace whose layout won't be
  -- recalculated (another monitor), so raise it here instead of waiting.
  local new = field(w, "stable_id")
  for id, col in pairs(lowered) do
    if id ~= new and not (last_ffm and col.bg and col.bg[new]) then
      lowered[id], col.raised_mode = nil, "top"
      later(function()
        pcall(hl.dispatch, hl.dsp.window.alter_zorder({ mode = "top", window = "stableid:" .. id }))
      end)
    end
  end
  local ws = field(w, "workspace")
  if refresh_pending or field(ws, "tiled_layout") ~= "lua:columns" then return end
  refresh_pending = true
  later(function()
    refresh_pending = false
    pcall(hl.dispatch, hl.dsp.layout("refresh"))
  end)
end)
