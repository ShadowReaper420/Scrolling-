-- Tests for columns.lua with a fake `hl`. Run: lua tests/columns_test.lua columns.lua
-- Test harness for columns.lua: a fake `hl` that behaves like Hyprland's
-- Lua layout API closely enough to exercise the layout's logic.
local LAYOUT = arg[1]

local WS = { id = 1, tiled_layout = "lua:columns" }
-- Scratch files under $TMPDIR when set (the Nix build sandbox has no /tmp), else fresh /tmp names
local function scratch(name)
  local dir = os.getenv("TMPDIR")
  if dir then return dir .. "/columns-test-" .. name end
  local f = os.tmpname(); os.remove(f); return f
end
local STATE_FILE = scratch("state.lua")    -- never the live layout's file in $XDG_RUNTIME_DIR
os.remove(STATE_FILE)
COLUMNS_CFG = { frames = false, close_hold = 1000, state_file = STATE_FILE }   -- most checks use exact geometry; frames get their own section
local MON = { name = "DP-2", x = 0, y = 0, active_workspace = WS, active_special_workspace = nil }
local AREA = { x = 0, y = 0, w = 1000, h = 500 }
local windows, order, placed, tags = {}, {}, {}, {}
local active, provider, handlers, timers = nil, nil, {}, {}
local failures, log_dispatch, raises = 0, {}, {}
local zmode = {}
local warp_at = nil   -- where the focused window was when it got focus (Hyprland warps the cursor there)

local function target_for(w, i)
  return { window = w, index = i, place = function(self, b)
    placed[w.stable_id] = { x = b.x, y = b.y, w = b.w, h = b.h } end }
end

local function ctx()
  local ts = {}
  for i, id in ipairs(order) do ts[#ts + 1] = target_for(windows[id], i) end
  return { area = AREA, targets = ts }
end

local function recalc() provider.recalculate(ctx()) end
local function fire(ev, ...) for _, f in ipairs(handlers[ev] or {}) do f(...) end end

local function selector_id(sel) return sel and sel:match("^stableid:(.+)$") end

hl = {
  layout = { register = function(name, p) assert(name == "columns"); provider = p end },
  on = function(ev, f) handlers[ev] = handlers[ev] or {}; table.insert(handlers[ev], f) end,
  timer = function(f, opts)
    assert(opts.type == "oneshot" and opts.timeout > 0, "bad timer opts")
    table.insert(timers, { f = f, long = opts.timeout > 1 })
  end,
  get_active_window = function() return active and windows[active] or nil end,
  get_loaded_plugins = function() return PLUGINS or { { name = "HyprWindowShade" } } end,
  get_cursor_pos = function() return CURSOR end,
  get_monitors = function() return { MON } end,
  get_windows = function()
    local list = {}
    for _, id in ipairs(order) do list[#list + 1] = windows[id] end
    return list
  end,
  notification = { create = function() end },
  dsp = {
    focus = function(o) return { kind = "focus", window = o.window } end,
    layout = function(m) return { kind = "layout", msg = m } end,
    window = {
      tag = function(o) return { kind = "tag", tag = o.tag, window = o.window } end,
      alter_zorder = function(o) return { kind = "zorder", mode = o.mode, window = o.window } end,
    },
  },
  dispatch = function(d)
    table.insert(log_dispatch, d.kind)
    if d.kind == "focus" then
      local id = selector_id(d.window); assert(windows[id], "focus on unknown window " .. tostring(d.window))
      warp_at = placed[id] and { x = placed[id].x, w = placed[id].w } or nil
      active = id; fire("window.active", windows[id])
    elseif d.kind == "tag" then
      local id = selector_id(d.window); assert(id, "tag without stableid selector")
      local sign, name = d.tag:sub(1, 1), d.tag:sub(2)
      assert(sign == "+" or sign == "-", "tag must be +/-")
      tags[id] = tags[id] or {}
      tags[id][name] = (sign == "+") or nil
      local list = {}
      for k in pairs(tags[id]) do list[#list + 1] = k end
      table.sort(list)
      windows[id].tags = list
    elseif d.kind == "zorder" then
      assert(d.mode == "top" or d.mode == "bottom", "unexpected z-order mode")
      table.insert(raises, selector_id(d.window))
      zmode[selector_id(d.window)] = d.mode
    elseif d.kind == "layout" then
      local r = provider.layout_msg(ctx(), d.msg); assert(r == true, "layout msg failed: " .. tostring(r))
      recalc()
    end
  end,
}

-- Runs the next-tick timers; with all = true, also the ones set for later.
local function run_timers(all)
  local n = 0
  while true do
    local i
    for k, t in ipairs(timers) do if all or not t.long then i = k; break end end
    if not i then break end
    local t = table.remove(timers, i); t.f(); n = n + 1
    assert(n < 1000, "timer loop")
  end
end

local function open(id)
  windows[id] = { stable_id = id, workspace = WS }
  table.insert(order, id)
  recalc()                                  -- newTarget -> recalculate (old window still active)
  active = id; fire("window.active", windows[id])   -- then the new window takes focus
  run_timers()
end

local function close(id, next_active)
  fire("window.close", windows[id])
  for i, x in ipairs(order) do if x == id then table.remove(order, i) end end
  windows[id], placed[id], tags[id] = nil, nil, nil
  recalc()
  fire("window.destroy")
  if active == id then active = next_active or order[#order]; if active then fire("window.active", windows[active]) end end
  run_timers()
  if not COLUMNS_HOLD_TEST then run_timers(true) end   -- let the close animation finish
end

local function msg(m)
  local r = provider.layout_msg(ctx(), m)
  assert(r == true, "layout_msg '" .. m .. "' -> " .. tostring(r))
  recalc(); run_timers()
end

local function check(cond, what)
  if cond then print("  ok   " .. what) else print("  FAIL " .. what); failures = failures + 1 end
end
local function px(id) return math.floor(placed[id].x + 0.5) end
local function has(id, t) return tags[id] and tags[id][t] == true end
local function cols_of(ids)   -- distinct x positions, left to right
  local xs, seen = {}, {}
  for _, id in ipairs(ids) do local x = px(id); if not seen[x] then seen[x] = true; xs[#xs + 1] = x end end
  table.sort(xs); return xs
end

dofile(LAYOUT)
assert(provider, "layout did not register")

print("opening a second window doesn't shrink the first")
open("n1")
check(placed["n1"].w == 1000, "a lone window fills the screen (" .. placed["n1"].w .. ")")
open("n2")
check(placed["n1"].w == 1000 and placed["n2"].w == 500,
      "n1 keeps its width (" .. placed["n1"].w .. "), n2 opens at the default (" .. placed["n2"].w .. ")")
check(px("n2") + placed["n2"].w <= 1000 and px("n2") >= 0, "and the view scrolls to the new window")
open("n3")
check(placed["n1"].w == 1000 and placed["n2"].w == 500, "a third window doesn't shrink either of them")
close("n3"); close("n2")
check(placed["n1"].w == 1000 and px("n1") == 0, "left alone again, n1 fills the screen")
msg("colresize 0.5"); open("n4"); close("n4")
check(placed["n1"].w == 500, "but a width set by hand stays when it's alone (" .. placed["n1"].w .. ")")
close("n1")

print("closing a window holds the view still for the close animation")
COLUMNS_HOLD_TEST = true
open("q1"); open("q2"); open("q3"); open("q4")
active = "q1"; fire("window.active", windows["q1"]); run_timers()
active = "q2"; fire("window.active", windows["q2"]); run_timers()
local before = px("q1")
close("q2", "q4")                                    -- Hyprland focuses q4, off screen
check(px("q1") == before and px("q4") + placed["q4"].w > 1000,
      "during the close animation the view doesn't scroll to q4 (q1 " .. px("q1") .. ", q4 at " .. px("q4") .. ")")
run_timers(true)                                      -- the close animation ends
check(px("q4") >= 0 and px("q4") + placed["q4"].w <= 1000,
      "afterwards it scrolls q4 on screen (" .. px("q4") .. ")")
-- the closed window's space stays empty until its animation is over
open("q5")                                            -- q1 | q3 | q4 | q5
active = "q3"; fire("window.active", windows["q3"]); run_timers()
local q4x = px("q4")
close("q3", "q4")
check(px("q4") == q4x, "q4 doesn't slide into q3's place during the close animation (" .. px("q4") .. ")")
run_timers(true)
check(px("q4") < q4x, "and moves in once it's over (" .. q4x .. " -> " .. px("q4") .. ")")
msg("lock"); open("q6"); msg("unlock")                -- q4 and q6 share a column
local q6 = { x = placed["q6"].x, w = placed["q6"].w, h = placed["q6"].h }
close("q4", "q6")
check(placed["q6"].w == q6.w and placed["q6"].h == q6.h and placed["q6"].x == q6.x,
      "the same inside a column (q6 " .. placed["q6"].w .. "x" .. placed["q6"].h .. ")")
run_timers(true)
check(placed["q6"].w * placed["q6"].h > q6.w * q6.h,
      "then q6 fills the column (" .. q6.w .. "x" .. q6.h .. " -> " .. placed["q6"].w .. "x" .. placed["q6"].h .. ")")
-- without the shader plugin loaded there's nothing to wait for
PLUGINS = {}
open("q7")                                            -- q1 | q5 | q6 | q7
active = "q6"; fire("window.active", windows["q6"]); run_timers()
local q7x = px("q7")
close("q6", "q7")
check(px("q7") < q7x, "no shader plugin: the neighbour moves in straight away (" .. q7x .. " -> " .. px("q7") .. ")")
check(#timers == 0, "and nothing is left waiting")
PLUGINS = nil
COLUMNS_HOLD_TEST = nil
close("q7"); close("q5"); close("q1")

print("open three windows -> three columns")
open("a"); open("b"); open("c")
check(#cols_of({ "a", "b", "c" }) == 3, "a, b, c are in separate columns")
check(px("a") < px("b") and px("b") < px("c"), "new columns open to the right of the focused one")
check(has("c", "col_focus") and not has("a", "col_focus"), "focused column is tagged col_focus")

print("lock column b, open two windows -> they join b (dwindle)")
msg("focus l")                         -- focus b
check(active == "b", "focus l moves to the left column")
msg("lock")
check(has("b", "col_locked"), "locked column is tagged col_locked")
open("d"); open("e")
check(px("d") >= px("b") and px("d") < px("c") , "d opened inside locked column b")
check(px("e") >= px("b") and px("e") < px("c"), "e opened inside locked column b")
local B, D, E = placed["b"], placed["d"], placed["e"]
check(math.abs(B.h - 500) < 1 or math.abs(B.w - D.w) > 0 or B.y ~= D.y, "dwindle splits the column")
print(string.format("       b=%dx%d@%d,%d d=%dx%d@%d,%d e=%dx%d@%d,%d", B.w, B.h, B.x, B.y, D.w, D.h, D.x, D.y, E.w, E.h, E.x, E.y))
check(has("d", "col_locked") and has("e", "col_locked"), "new windows in the locked column get col_locked")

print("locked: focus and move stay inside the column")
local before = active
msg("focus r")
check(active ~= "c" and (active == "b" or active == "d" or active == "e"), "focus r cycles inside locked column (now " .. active .. ")")
msg("move r")
check(px(active) >= px("b") - 1 and px(active) < px("c"), "move r reorders inside locked column")

print("unlock: move into neighbouring column")
msg("lock")
check(not has("b", "col_locked"), "unlock clears col_locked")
active = "e"; fire("window.active", windows["e"]); run_timers()
local bx, dx, cx = px("b"), px("d"), px("c")
msg("move r")
check(px("b") > px("c") and px("d") > px("c") and px("e") > px("c"), "unlocked move r moves the whole column b,d,e past c")
check(math.abs((px("d") - px("b")) - (dx - bx)) < 1, "the column's windows stay together when it moves")
msg("move l")
check(px("b") < px("c") and px("e") < px("c"), "move l moves the column back")
msg("movewin r")
check(px("e") > px("c") and px("e") < px("c") + 500 and placed["c"].w < 500, "movewin r puts only e into column c (split beside c)")
check(px("b") < px("c") and px("d") < px("c"), "movewin leaves b and d in their column")
check(has("e", "col_focus") and has("c", "col_focus") and not has("b", "col_focus"), "focus tag follows e into column c")

print("movewin at the right edge makes a new column, expel")
msg("movewin r")
check(px("e") > px("c"), "movewin r from the last column opens a new one")
active = "d"; fire("window.active", windows["d"]); run_timers()
msg("expel")
check(px("d") ~= px("b"), "expel moves d into its own column")

print("scrolling: focused column stays on screen")
msg("colresize 1.0")
local fx = px(active)
check(fx >= 0 and fx < 1000, "full-width focused column is on screen (x=" .. fx .. ")")
msg("focus l"); msg("focus l")
check(px(active) >= 0 and px(active) < 1000, "after focusing left, it is on screen (x=" .. px(active) .. ")")
msg("colresize +conf")
check(true, "colresize +conf accepted")
msg("swapcol l")
check(true, "swapcol accepted")

print("inner layouts")
msg("inner next")
msg("inner dwindle")
local r = provider.layout_msg(ctx(), "inner nope")
check(type(r) == "string", "unknown inner layout is rejected with a message")
r = provider.layout_msg(ctx(), "bogus")
check(type(r) == "string", "unknown message is rejected with a message")

print("config reload: columns and lock come back from tags")
active = "b"; fire("window.active", windows["b"]); run_timers()
msg("movewin r")                         -- b joins the next column, so it holds 2 windows
local grp = {}
for _, id in ipairs(order) do grp[id] = px(id) end
msg("lock")
local locked_before = {}
for _, id in ipairs(order) do locked_before[id] = has(id, "col_locked") end
local tagged = 0
for _, id in ipairs(order) do
  for _, t in ipairs(windows[id].tags or {}) do if t:match("^colid_%d+$") then tagged = tagged + 1 end end
end
check(tagged == #order, "every window carries one colid tag (" .. tagged .. "/" .. #order .. ")")
-- simulate Hyprland re-running the config: fresh Lua state, same windows and tags
-- (no state file here: this checks the colid tags alone)
run_timers(); os.remove(STATE_FILE)
provider, handlers, timers = nil, {}, {}
dofile(LAYOUT)
recalc(); run_timers()
local function col_of(id)
  for _, t in ipairs(windows[id].tags or {}) do
    local n = t:match("^colid_(%d+)$"); if n then return n end
  end
end
local span, members = {}, {}
for _, id in ipairs(order) do
  local c, b = col_of(id), placed[id]
  members[c] = (members[c] or 0) + 1
  local s = span[c] or { lo = math.huge, hi = -math.huge }
  s.lo, s.hi = math.min(s.lo, b.x), math.max(s.hi, b.x + b.w)
  span[c] = s
end
local multi = 0
for _, n in pairs(members) do if n > 1 then multi = multi + 1 end end
check(multi >= 1, "a multi-window column survives the reload")
local separate = true
for a, sa in pairs(span) do for b, sb in pairs(span) do
  if a ~= b and sa.lo < sb.hi - 1 and sb.lo < sa.hi - 1 then separate = false end
end end
check(separate, "after reload, windows sharing a colid tag form one column and columns don't overlap")
local lock_ok = true
for _, id in ipairs(order) do
  if locked_before[id] ~= has(id, "col_locked") then lock_ok = false end
end
check(lock_ok, "the locked column is still locked after reload")
open("z1")
check(col_of("z1") ~= nil and has("z1", "col_locked"), "a new window after reload joins the still-locked column")
msg("lock")
close("z1")

print("close windows -> state pruned")
close("e"); close("d")
check(placed["e"] == nil and tags["e"] == nil, "closed window gone")
for _, id in ipairs(order) do check(placed[id] and placed[id].w > 0, id .. " still placed") end
close("a"); close("b"); close("c")
check(#order == 0, "all windows closed without errors")

print("opening another column doesn't rearrange windows inside a column (starting alone)")
open("p1"); msg("lock"); open("p2"); open("p3"); msg("lock")
local function shape()
  local a, b, c = placed["p1"], placed["p2"], placed["p3"]
  return { b.x > a.x, c.x > a.x, math.abs(b.x - c.x) < 1, c.y > b.y }
end
local before_shape = shape()
open("p4")
local after_shape = shape()
local same = true
for i = 1, #before_shape do if before_shape[i] ~= after_shape[i] then same = false end end
check(same, "p1 stays left with p2 above p3 after a new column opens")
close("p4"); close("p3"); close("p2"); close("p1")


print("SUPER+V resizes a lone locked column; focuscol carries the lock")
open("q1"); msg("lock"); open("q2")
local function colw(a, b) return math.floor(placed[a].w + placed[b].w + 0.5) end
check(colw("q1", "q2") == 1000, "a lone, never-resized column fills the screen")
msg("colresize +conf")
check(colw("q1", "q2") == 667, "SUPER+V gives it 0.667 of the screen (" .. colw("q1", "q2") .. ")")
msg("colresize +conf")
check(colw("q1", "q2") == 1000, "SUPER+V again gives 1.0")
msg("colresize +conf")
check(colw("q1", "q2") == 500, "and again 0.5; the width is kept, not stretched")
msg("lock")
open("q3")                                  -- unlocked: q3 gets its own column
msg("focuscol l")
check(active == "q1" or active == "q2", "focuscol l focuses the neighbouring column")
msg("lock")
check(has(active, "col_locked"), "locked the q1/q2 column")
msg("focuscol r")
check(active == "q3", "focuscol r leaves a locked column")
check(has("q3", "col_locked") and not has("q1", "col_locked") and not has("q2", "col_locked"),
      "the lock moved with focus to q3's column")
open("q4")
check(has("q4", "col_locked") and math.abs(px("q4") - px("q3")) < 500, "new windows open in the column the lock moved to")
msg("focus l")
check(active == "q3" or active == "q4", "plain focus still stays inside the locked column")
msg("lock")
close("q4"); close("q3"); close("q2"); close("q1")

print("center inner layout (pyprland layout_center)")
open("c1"); msg("lock"); open("c2"); open("c3")    -- c3 focused, lone locked column
local nraise = #raises
msg("inner center")
local C = placed["c3"]
check(math.abs(C.x - 6) < 1 and math.abs(C.y - 16) < 1 and math.abs(C.w - 988) < 1 and math.abs(C.h - 468) < 1,
      string.format("main window c3 is 6px in from the sides, with a 16px strip above and below (%dx%d@%d,%d)", C.w, C.h, C.x, C.y))
local B1, B2 = placed["c1"], placed["c2"]
check(math.abs(B1.w - 972) < 1 and math.abs(B1.h - 468) < 1 and math.abs(B2.w - 972) < 1 and math.abs(B2.h - 468) < 1,
      "the other windows are cards as tall as it, 14px in from the sides (c1 " .. B1.w .. "x" .. B1.h .. ")")
check(math.abs(B1.x - 14) < 1 and math.abs(B2.x - 14) < 1, "the cards are centered behind it")
check(math.abs(B1.y) < 1 and math.abs(B2.y + B2.h - 500) < 1,
      string.format("c1 peeks out 16px above (y=%d), c2 16px below (bottom=%d)", B1.y, B2.y + B2.h))
check(#raises == nraise + 3 and raises[#raises] == "c3" and zmode["c3"] == "bottom",
      "cards are stacked, then focused c3 goes to the bottom of the stack (drawn on top as the focused window, first in line for the mouse)")
check(has("c1", "col_bg") and has("c2", "col_bg") and not has("c3", "col_bg"),
      "background windows are tagged col_bg (no_follow_mouse), the main window isn't")
msg("refresh")
check(#raises == nraise + 3, "no extra restacking when nothing changed")
msg("focus u")                                       -- locked: cycles inside the column
local main = active
check(main ~= "c3" and math.abs(placed[main].y - 16) < 1 and math.abs(placed[main].w - 988) < 1,
      "keyboard focus brings " .. main .. " to the center")
check(raises[#raises] == main and zmode[main] == "bottom", main .. " is restacked the same way")
check(not has(main, "col_bg") and has("c3", "col_bg"), "col_bg moves off the new main window and onto c3")
local before = #raises
local other = (main == "c1") and "c2" or "c1"
active = other; fire("window.active", windows[other], 1); run_timers()   -- focus-follows-mouse
check(math.abs(placed[main].y - 16) < 1 and #raises == before,
      "focus-follows-mouse onto " .. other .. " does not re-center or raise")
check(has(other, "col_bg") and not has(main, "col_bg"), "focus-follows-mouse leaves the col_bg tags alone")
active = other; fire("window.active", windows[other], 16); run_timers()  -- click
check(math.abs(placed[other].y - 16) < 1 and raises[#raises] == other, "clicking " .. other .. " centers and restacks it")
open("c9"); msg("unlock"); msg("expel")              -- c9 into its own column
check(active == "c9" and zmode[other] == "top", "focus in another column raises the center window over its background")
active = other; fire("window.active", windows[other]); run_timers()
check(zmode[other] == "bottom", "focusing it again puts it back at the bottom")
close("c9"); msg("lock")
-- focus moving to a window on another monitor (another layout) must still raise it
active = "ext"; fire("window.active", { stable_id = "ext", workspace = { tiled_layout = "dwindle" } }, 1); run_timers()
check(zmode[other] == "top", "focus on another monitor raises the center window over its cards")
active = other; fire("window.active", windows[other], 1); run_timers()
check(zmode[other] == "bottom", "and coming back lowers it again")
open("c5"); open("c6")                               -- c6 focused, four cards behind it
local ups, downs, far = {}, {}, {}
for _, k in ipairs({ "c1", "c2", "c3", "c5" }) do
  local b = placed[k]
  if b.y < 25 then ups[#ups + 1] = b.y else downs[#downs + 1] = b.y + b.h end
  far[k] = math.abs(b.y) < 1 or math.abs(b.y + b.h - 500) < 1
end
table.sort(ups); table.sort(downs)
check(#ups == 2 and math.abs(ups[1]) < 1 and math.abs(ups[2] - 16) < 1 and math.abs(placed["c6"].y - 32) < 1,
      "with four cards, two step out above the main window 16px apart (tops " .. table.concat(ups, ", ") .. ")")
check(#downs == 2 and math.abs(downs[1] - 484) < 1 and math.abs(downs[2] - 500) < 1 and math.abs(placed["c6"].h - 436) < 1,
      "and two below (bottoms " .. table.concat(downs, ", ") .. ")")
local n = #raises
check(raises[n] == "c6" and far[raises[n - 4]] and far[raises[n - 3]] and not far[raises[n - 2]] and not far[raises[n - 1]],
      "farthest cards are stacked first, nearest last, then the main window")
close("c6"); close("c5")
msg("inner next")
local D = placed["c1"]
check(D.y < 1 and placed["c2"].x >= 0, "inner next cycles back to dwindle")
check(not has("c1", "col_bg") and not has("c2", "col_bg") and not has("c3", "col_bg"),
      "dwindle clears col_bg from every window")
msg("lock")
close("c3"); close("c2"); close("c1")
local any_framed = false
for id in pairs(tags) do if tags[id]["col_framed"] then any_framed = true end end
check(not any_framed, "with frames off, no window is tagged col_framed")

print("dwindle tree: new windows split the focused window")
open("t1"); msg("lock"); open("t2")
check(placed["t2"].x > placed["t1"].x and placed["t2"].y == placed["t1"].y,
      "in a wide lone column the second window opens beside the first")
open("t3")
local function box(id) local p = placed[id]; return string.format("%d,%d,%d,%d", p.x, p.y, p.w, p.h) end
local b2, b3 = box("t2"), box("t3")
active = "t1"; fire("window.active", windows["t1"]); run_timers()
local T1 = placed["t1"]
local t1x, t1y, t1w, t1h = T1.x, T1.y, T1.w, T1.h
open("t4")
check(box("t2") == b2 and box("t3") == b3, "opening t4 with t1 focused leaves t2 and t3 where they were")
local T4 = placed["t4"]
check(T4.x >= t1x - 1 and T4.y >= t1y - 1 and T4.x + T4.w <= t1x + t1w + 1 and T4.y + T4.h <= t1y + t1h + 1,
      "t4 opens next to t1, inside the space t1 had")
close("t4")
check(box("t1") == "0,0,500,500" and box("t2") == b2, "closing t4 gives its space back to t1")
active = "t2"; fire("window.active", windows["t2"]); run_timers()
msg("move d")
check(box("t3") == b2 and box("t2") == b3, "move d swaps t2 and t3 on screen")
msg("lock")
close("t3"); close("t2"); close("t1")

print("16:9 screen (2560x1440): dwindle splits follow the on-screen box")
AREA.w, AREA.h = 2560, 1440
open("w1"); msg("lock"); open("w2")
check(placed["w2"].x > placed["w1"].x and placed["w2"].y == placed["w1"].y,
      "lone column: the second window opens beside the first, not below")
open("w3")                                   -- w2 focused, w2 is now tall
check(placed["w3"].x == placed["w2"].x and placed["w3"].y > placed["w2"].y,
      "the third window splits the tall second window top/bottom")
msg("lock")
close("w3"); close("w2"); close("w1")
AREA.w, AREA.h = 1000, 500

print("column frames for the overlay")
local frame_file = scratch("frames.json")
COLUMNS_CFG = { frames = true, frame_padding = 8, frame_file = frame_file, close_hold = 1000,
                state_file = STATE_FILE }
provider, handlers, timers = nil, {}, {}
dofile(LAYOUT)
open("f1"); msg("lock"); open("f2"); msg("lock")   -- column 1: f1 + f2
open("f3")                                         -- column 2: f3 alone, focused
local function read_frames()
  local fh = io.open(frame_file); if not fh then return nil end
  local txt = fh:read("a"); fh:close(); return txt
end
local function count(txt) local n = 0; for _ in (txt or ""):gmatch('"state"') do n = n + 1 end; return n end
local txt = read_frames()
check(txt ~= nil and txt:match('"name":"DP%-2"') ~= nil, "frames file written with the monitor")
check(count(txt) == 1, "only the column with two windows has a frame (" .. count(txt) .. ")")
check((txt or ""):match('"state":"normal"') ~= nil, "it isn't focused, so it's marked normal")
local right = math.max(placed["f1"].x + placed["f1"].w, placed["f2"].x + placed["f2"].w)
check(placed["f1"].y >= 8 and right <= px("f3") - 8, "windows in the framed column are inset by frame_padding")
check(placed["f3"].y == 0 and math.abs(placed["f3"].h - 500) < 1, "the single-window column isn't padded")
check(has("f1", "col_framed") and has("f2", "col_framed") and not has("f3", "col_framed"),
      "windows in the framed column are tagged col_framed (thinner borders), the single window isn't")
msg("lock")                                        -- lock f3's single-window column
txt = read_frames()
check(count(txt) == 2 and (txt or ""):match('"state":"locked"') ~= nil, "a locked single-window column gets a locked frame")
check(has("f3", "col_framed"), "and its window is tagged col_framed")
msg("lock")
check(count(read_frames()) == 1, "unlocking it removes that frame again")
check(not has("f3", "col_framed"), "and the col_framed tag")
msg("focuscol l"); msg("lock")
txt = read_frames()
check((txt or ""):match('"state":"locked"') ~= nil, "locked column marked locked")
MON.active_special_workspace = { id = -99 }
fire("workspace.special_active"); run_timers()
txt = read_frames()
check(txt and not txt:match('"state"'), "an open special workspace hides the regular workspace's frames")
check((txt or ""):match('"layer":"top"') ~= nil, "and moves the overlay above windows")
-- when the open special workspace is one with framed columns, they're shown
MON.active_special_workspace = WS
fire("workspace.special_active"); run_timers()
txt = read_frames()
check((txt or ""):match('"state":"locked"') ~= nil and (txt or ""):match('"layer":"top"') ~= nil,
      "a special workspace's columns are framed while it's open, above windows")
MON.active_special_workspace = nil
fire("workspace.special_active"); run_timers()
check((read_frames() or ""):match('"layer":"bottom"') ~= nil, "closing it moves the overlay back below windows")
MON.active_workspace = { id = 2 }
fire("workspace.active"); run_timers()
txt = read_frames()
check(txt and not txt:match('"state"'), "switching to another workspace hides this workspace's frames")
MON.active_workspace = WS
fire("workspace.active"); run_timers()
check(count(read_frames()) == 1, "switching back shows them again")
msg("lock")
close("f3")
check(count(read_frames()) == 1, "closing the single-window column keeps the other frame")
close("f2")
check(count(read_frames()) == 0, "a column down to one window loses its frame")
close("f1")
txt = read_frames()
check(txt ~= nil and count(txt) == 0, "closing every window on the workspace leaves no frames")
os.remove(frame_file)
COLUMNS_CFG = { frames = false, close_hold = 1000, state_file = STATE_FILE }

print("focus scrolls before Hyprland warps the cursor (no jumping to the other monitor)")
open("m1"); open("m2"); open("m3")          -- three 500px columns, only two fit
active = "m1"; fire("window.active", windows["m1"]); run_timers()
msg("focus l")
msg("focus r"); msg("focus r")
check(active == "m3", "focus r twice reaches the third column")
check(warp_at and warp_at.x >= 0 and warp_at.x + warp_at.w <= 1000,
      "it was already scrolled on screen when focused (" .. (warp_at and (warp_at.x .. ".." .. (warp_at.x + warp_at.w)) or "?") .. ")")
close("m3"); close("m2"); close("m1")

print("mouse focus doesn't scroll the view; keyboard and clicks still do")
open("h1"); open("h2"); open("h3")
msg("colresize 0.667")                       -- h3 wider, so h2 ends up half off screen
local h2x = px("h2")
check(h2x < 0, "h2 is partly off screen to the left (x=" .. h2x .. ")")
active = "h2"; fire("window.active", windows["h2"], 1); run_timers()   -- hover
check(px("h2") == h2x, "hovering h2 leaves the view where it was (x=" .. px("h2") .. ")")
check(has("h2", "col_focus"), "but h2's column is the focused one")
active = "h3"; fire("window.active", windows["h3"], 1); run_timers()   -- hover back
active = "h2"; fire("window.active", windows["h2"], 16); run_timers()  -- click
check(px("h2") >= 0, "clicking h2 scrolls it on screen (x=" .. px("h2") .. ")")
active = "h3"; fire("window.active", windows["h3"]); run_timers()
msg("focus l")
check(active == "h2" and px("h2") >= 0, "keyboard focus scrolls too (x=" .. px("h2") .. ")")
active = "h3"; fire("window.active", windows["h3"]); run_timers()
msg("lock"); open("h4"); msg("unlock")      -- h3 | h4 share the last column
active = "h2"; fire("window.active", windows["h2"]); run_timers()
active = "h3"; fire("window.active", windows["h3"], 1); run_timers()   -- hover into the last column
local h4x = px("h4")
active = "h4"; fire("window.active", windows["h4"]); run_timers()      -- keyboard, same column
check(h4x + placed["h4"].w > 1000 and px("h4") + placed["h4"].w <= 1000, "keyboard focus inside a hovered column brings it on screen (h4 " .. h4x .. " -> " .. px("h4") .. ")")
close("h4"); close("h3"); close("h2"); close("h1")

print("master inner layout: master beside an evenly split stack")
-- (frames are on here, so a multi-window column is inset by frame_padding = 8)
local P, BW, BH = 8, 984, 484
local function near(a, b) return math.abs(a - b) < 1 end
open("ma"); msg("colresize 1.0"); msg("lock"); open("mb"); open("mc")
msg("inner master")
local A, B, C = placed["ma"], placed["mb"], placed["mc"]
check(near(A.x, P) and near(A.w, BW * 0.6) and near(A.h, BH),
      string.format("ma is the master on the left at 60%% (%.1fx%.1f@%.1f)", A.w, A.h, A.x))
check(near(B.x, P + BW * 0.6) and near(C.x, B.x) and near(B.w, BW * 0.4)
      and near(B.h, BH / 2) and near(C.h, BH / 2) and near(C.y, P + BH / 2),
      "mb and mc share the stack beside it, one above the other")
open("md")
check(near(placed["ma"].w, BW * 0.6) and near(placed["md"].h, BH / 3),
      "a new window joins the stack, the master keeps its size")
active = "mc"; fire("window.active", windows["mc"]); run_timers()
msg("master")
check(near(placed["mc"].x, P) and near(placed["mc"].w, BW * 0.6) and near(placed["ma"].x, P + BW * 0.6),
      "master makes the focused window the master; the old one joins the stack")
msg("colresize 0.3")
check(near(placed["mc"].w, 300 - 2 * P) and near(placed["mc"].h, BH * 0.6),
      string.format("in a narrow column the master goes on top (%.1fx%.1f)", placed["mc"].w, placed["mc"].h))
msg("unlock"); close("md"); close("mc"); close("mb"); close("ma")

print("dragging a window onto another one's top or bottom half joins its column")
-- Hyprland floats a tiled window while it's dragged (it leaves the layout) and
-- tiles it again on drop; by then it sits where it was dropped.
-- onto: the window to drop on (aimed at once the others have reflowed),
-- part: "top" or "bottom" half, or nil for an empty spot
local function drag(id, onto, part)
  for i, k in ipairs(order) do if k == id then table.remove(order, i) end end
  recalc(); run_timers()
  local x, y = 5000, 5000
  if onto then
    local B = placed[onto]
    x = B.x + B.w / 2
    y = (part == "top") and (B.y + B.h * 0.25) or (B.y + B.h * 0.75)
  end
  windows[id].at = { x = x - 10, y = y - 10 }; CURSOR = { x = x, y = y }
  table.insert(order, id)
  recalc(); active = id; fire("window.active", windows[id]); run_timers()
  windows[id].at = nil; CURSOR = nil
end
COLUMNS_HOLD_TEST = nil
open("da"); open("db"); open("dc")                -- da | db | dc
local function col(id) for k, v in pairs(tags[id] or {}) do local n = k:match("^colid_(%d+)$"); if n and v then return n end end end
drag("dc", "da", "bottom")
check(col("dc") == col("da") and placed["dc"].y > placed["da"].y,
      "dropped on da's bottom half: dc joins da's column, below it")
check(math.abs(placed["dc"].x - placed["da"].x) < 1, "stacked one over the other, not side by side")
drag("db", "da", "top")
check(col("db") == col("da") and placed["db"].y < placed["da"].y,
      "dropped on da's top half: db goes above it")
local before = col("db")
drag("db")                                        -- dropped over nothing
check(col("db") == before, "dropped over no window: it goes back to its own column")
CURSOR = { x = placed["da"].x + 5, y = placed["da"].y + 5 }
open("dn")                                        -- a new window, cursor over da
check(col("dn") ~= col("da"), "a newly opened window isn't affected by where the cursor is")
CURSOR = nil
close("dn"); close("db"); close("dc"); close("da")

print("emptying a workspace doesn't leave its state behind")
-- Hyprland doesn't run the layout for a workspace with no tiled windows, so
-- nothing gets cleaned up at the moment the last one goes.
open("la"); msg("lock")
check(has("la", "col_locked"), "la's column is locked")
close("la")                                       -- the workspace is empty now
open("lb")
check(not has("lb", "col_locked"), "a window opened afterwards isn't in a stale locked column")
close("lb")

local function colid(id)
  local n = 0; local which
  for k, v in pairs(tags[id] or {}) do if v and k:match("^colid_%d+$") then n = n + 1; which = k end end
  return which, n
end
WS.id = 9; open("mv")                             -- (9 -> 4: an order where the stale tags won)
local before = colid("mv")
WS.id = 4; msg("refresh"); run_timers()            -- its only window moves to workspace 4
local after, n = colid("mv")
WS.id = 1
check(n == 1 and after ~= before, "moving a workspace's only window elsewhere gives it its new column's tag ("
      .. tostring(before) .. " -> " .. tostring(after) .. ")")
WS.id = 4; close("mv"); WS.id = 1

print("arrow focus reaches side-by-side windows inside a column first")
open("s1"); msg("lock"); open("s2"); msg("lock")   -- column 1: s1 | s2 (side by side)
open("s3")                                         -- column 2
active = "s1"; fire("window.active", windows["s1"]); run_timers()
check(placed["s2"].x > placed["s1"].x and placed["s2"].y == placed["s1"].y, "s1 and s2 sit side by side")
msg("focus r")
check(active == "s2", "focus r from s1 goes to s2 beside it, not to the next column")
msg("focus r")
check(active == "s3", "focus r from s2 then goes to the next column")
msg("focus l"); check(active == "s2", "focus l comes back to s2 (the column's last focused window)")
msg("focus l"); check(active == "s1", "and focus l again reaches s1")
close("s3"); close("s2"); close("s1")

print("resize: windows inside a column, and the column itself")
-- (frames are still on, so a multi-window column's inner box is 984x484 at 8,8)
local function focus(id) active = id; fire("window.active", windows[id]); run_timers() end
open("r1"); msg("colresize 1.0"); msg("lock"); open("r2")      -- r1 | r2 side by side
focus("r1")
check(near(placed["r1"].w, 492) and near(placed["r2"].w, 492), "r1 and r2 start at half each")
msg("resize 0.1 0")
check(near(placed["r1"].w, 592) and near(placed["r2"].w, 392) and near(placed["r2"].x, 8 + 592),
      string.format("dwindle: resize 0.1 0 on the left window moves the split 100px right (%.1f | %.1f)", placed["r1"].w, placed["r2"].w))
local h = placed["r2"].h
focus("r2"); msg("resize 0 0.1")
check(near(placed["r2"].h, h) and near(placed["r1"].w, 592), "with no split above or below, resize 0 0.1 changes nothing")
open("r3")                                                    -- r2 is taller than wide: r2 over r3
check(near(placed["r3"].x, placed["r2"].x) and placed["r3"].y > placed["r2"].y, "r3 splits r2 vertically")
focus("r3"); msg("resize 0 -0.1")
check(near(placed["r3"].h, 242 - 50) and near(placed["r2"].h, 242 + 50) and near(placed["r1"].w, 592),
      string.format("dwindle: the nearest split of that direction moves, the others stay (r2 %.1f, r3 %.1f)", placed["r2"].h, placed["r3"].h))
msg("resize 0.1 0")
check(near(placed["r3"].w, 492) and near(placed["r2"].w, 492) and near(placed["r1"].w, 492),
      "dwindle: a window on the right grows sideways by moving the r1 | (r2 over r3) split left")

msg("inner master")                                           -- master r1, stack r2 over r3
focus("r1"); msg("resize 0.1 0")
check(near(placed["r1"].w, 984 * 0.6 + 100) and near(placed["r2"].x, 8 + 984 * 0.6 + 100),
      string.format("master: the master widens by 100px (%.1f)", placed["r1"].w))
focus("r3"); msg("resize 0.1 0")
check(near(placed["r1"].w, 984 * 0.6), "master: a stack window widens by moving the line back")
msg("resize 0 0.1")
check(near(placed["r3"].h, 242 + 50) and near(placed["r2"].h, 242 - 50) and near(placed["r3"].y, 8 + 242 - 50),
      string.format("master: a stack window takes 50px more of the stack (r2 %.1f, r3 %.1f)", placed["r2"].h, placed["r3"].h))
open("r4")
check(near(placed["r2"].h + placed["r3"].h + placed["r4"].h, 484) and placed["r3"].h > placed["r2"].h,
      "master: a new stack window fits in, r3 stays the biggest")
close("r4")

msg("inner center")
focus("r1"); local cw = placed["r1"].w
msg("resize -0.2 0")
check(near(placed["r1"].w, cw - 200) and near(placed["r1"].x + placed["r1"].w / 2, 500),
      string.format("center: the main window narrows by 200px and stays centered (%.1f -> %.1f)", cw, placed["r1"].w))
msg("unlock"); close("r3")
do  -- r3 had a stack share (master) and a leaf in the column's dwindle tree
  local f = io.open(STATE_FILE); local txt = f and f:read("*a") or ""; if f then f:close() end
  check(txt:find('"r1"') and not txt:find('"r3"'), "a closed window's leftovers (stack share, tree leaf) aren't kept or saved")
end
close("r2"); close("r1")

open("q1"); msg("colresize 0.5"); open("q2")
focus("q1"); msg("resize 0.1 0")
check(near(placed["q1"].w, 600) and near(placed["q2"].x - placed["q1"].x, 600),
      "a window alone in its column: resize 0.1 0 widens the column to 60%")
msg("resize -0.6 0")
check(near(placed["q1"].w, 100), "and the column can't get narrower than 10%")
local ok = provider.layout_msg(ctx(), "resize 0.1")
check(type(ok) == "string", "resize with one number is an error")
close("q2"); close("q1")

print("state file: a config reload puts every window back exactly")
local function reload(extra)
  run_timers()                                  -- the save runs from a timer
  COLUMNS_CFG = { frames = true, frame_padding = 8, frame_file = frame_file, close_hold = 1000,
                  state_file = STATE_FILE }
  for k, v in pairs(extra or {}) do COLUMNS_CFG[k] = v end
  provider, handlers, timers = nil, {}, {}
  dofile(LAYOUT)
  recalc(); run_timers()
end
local function snapshot(ids)
  local s = {}
  for _, id in ipairs(ids) do local b = placed[id]; s[id] = { b.x, b.y, b.w, b.h } end
  return s
end
local function same(a, b)
  for id, r in pairs(a) do
    local q = b[id]
    if not q then return false, id .. " missing" end
    for i = 1, 4 do if not near(r[i], q[i]) then return false, string.format("%s: %s vs %s", id, table.concat(r, ","), table.concat(q, ",")) end end
  end
  return true
end
reload()                                        -- the frames config, with a state file
-- column A: s1 | (s2 over s3), dwindle, resized; column B: s4 s5 s6 in master with a resized
-- stack, locked; column C: s7 s8 in center at a fixed width
open("s1"); msg("colresize 0.8"); msg("lock"); open("s2")
msg("resize 0.1 0")                             -- s2 is narrower than tall now
open("s3"); focus("s3"); msg("resize 0 -0.1"); msg("lock")
open("s4"); msg("lock"); open("s5"); open("s6")
msg("inner master"); focus("s6"); msg("resize 0 0.1"); msg("resize -0.05 0")
open("s7")                                      -- joins the locked column B
msg("movewin r")                                -- ...and leaves it for a new column C
focus("s7"); msg("unlock"); msg("colresize 0.6")
local fs = io.open(STATE_FILE); check(fs ~= nil, "the layout writes its state file"); if fs then fs:close() end
focus("s5"); msg("lock")
open("s8")                                      -- into the locked column B
msg("movewin r")                                -- s8 joins C
msg("inner center"); focus("s7")
focus("s5")
local ids = { "s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8" }
local before = snapshot(ids)
local lock_before = {}
for _, id in ipairs(ids) do lock_before[id] = has(id, "col_locked") end
-- Hyprland lists the windows in another order after the reload
local shuffled = {}
for i = #order, 1, -1 do shuffled[#shuffled + 1] = order[i] end
for i, id in ipairs(shuffled) do order[i] = id end
reload()
local ok, why = same(before, snapshot(ids))
check(ok, "after a reload, every window is back in the same place and size" .. (why and (" (" .. why .. ")") or ""))
local lock_same = true
for _, id in ipairs(ids) do if lock_before[id] ~= has(id, "col_locked") then lock_same = false end end
check(lock_same, "the locked column is still locked")
focus("s7"); msg("focus d")
check(active == "s8", "the column's window order came back (focus d from s7 reaches s8)")
open("s9")
check(near(placed["s9"].x, placed["s5"].x) and has("s9", "col_locked"), "a new window still joins the locked column")
close("s9")

print("state file: ignored by another Hyprland instance and when it's broken")
before = snapshot(ids)
reload({ instance = "another-hyprland" })
ok = same(before, snapshot(ids))
check(not ok, "a state file from another Hyprland instance is ignored")
check(has("s5", "col_locked") and has("s6", "col_locked"), "...and the colid tags still rebuild the columns and the lock")
local fh = io.open(STATE_FILE, "w"); fh:write("return {{{ broken"); fh:close()
reload()
check(placed["s1"] ~= nil and has("s5", "col_locked"), "a broken state file is ignored")
os.remove(STATE_FILE)
reload({ state_file = false })
local nf = io.open(STATE_FILE)
check(nf == nil, "state_file = false writes nothing"); if nf then nf:close() end
for _, id in ipairs(ids) do close(id) end
reload()

print("closing the focused window keeps focus in its column")
open("f1"); open("f2"); open("f3")
active = "f2"; fire("window.active", windows["f2"]); run_timers()
msg("movewin r")                                  -- f2 joins f3's column
local function colid(id) for _, t in ipairs(windows[id].tags or {}) do if t:match("^colid_") then return t end end end
check(colid("f2") == colid("f3") and colid("f1") ~= colid("f2"), "f2 and f3 share a column, f1 is beside it")
close("f2", "f1")                                 -- Hyprland would pick f1, in the other column
check(active == "f3", "focus goes to f3, in the same column (" .. tostring(active) .. ")")
open("f4"); active = "f4"; fire("window.active", windows["f4"]); run_timers()
active = "f3"; fire("window.active", windows["f3"]); run_timers()
close("f4", "f3")                                 -- not the focused window: focus stays
check(active == "f3", "closing an unfocused window doesn't move focus (" .. tostring(active) .. ")")
close("f3", "f1")                                 -- alone in its column: Hyprland's pick stands
check(active == "f1", "closing a window alone in its column leaves focus to Hyprland (" .. tostring(active) .. ")")
close("f1")

local nfocus = 0
for _, k in ipairs(log_dispatch) do if k == "focus" then nfocus = nfocus + 1 end end
print(string.format("dispatches: %d total, %d focus", #log_dispatch, nfocus))
print(failures == 0 and "ALL PASSED" or (failures .. " FAILED"))
os.exit(failures == 0 and 0 or 1)
