-- RexWeb's watcher: one per Rex server, run by RexWeb as `rex [-S HOST] do watch.lua --all --args '{"fifo": PATH}'`.
-- It holds one connection to the server and writes a JSON line for each fact RexWeb needs:
--   {"sync": {"marks": [...], "failed": [...]}}  every marked, labelled pane, once at start
--   {"mark": {session, block, title, label}}     a labelled terminal's title became marked
--   {"unmark": BLOCK}                            a marked title lost its mark
--   {"session": S, "view": VIEW, "gone": [...]}  a panel session's view, and its panels the view no longer has
--   {"block": B, "size": SIZE}                   a panel's size, with each client's desired size
--   {"alive": true}                              every 30 s, while the server answers
-- RexWeb writes requests as JSON lines to the FIFO at rex.args.fifo, each an object with one key, and closes the FIFO
-- when the watcher ends; the watcher ends when RexWeb closes it. `requests` below lists them: the panels RexWeb holds on
-- this server, sent whenever they change, and the changes RexWeb makes to the server's sessions, each one call or two
-- on the open connection.

local TERMINAL = "com.superlogical.terminal"
local panes = {}    -- session -> {block = true}: RexWeb's panels
local labels = {}   -- block -> label, for terminal blocks in views read so far
local marked = {}   -- block -> session, for blocks whose title is marked and whose label claims them
local titled = {}   -- block -> {session, title}, for blocks whose title is marked but whose label doesn't claim them
local attached = {}
local cli = {}      -- CLI clients, whose comings and goings change no pane
local dirty, sized = {}, {}
local flushing

local function emit(t) io.write(rex.json.encode(t), "\n"); io.stdout:flush() end
local function claims(l) return l == "rexweb" or (l or ""):sub(1, 7) == "rexweb " end
local function marks(t) return (t or ""):sub(1, 7) == "rexweb " end

local function blocks(v, f)
  for _, w in ipairs(v.windows or {}) do
    for _, l in ipairs(w.layers or {}) do
      for _, b in ipairs(l.blocks or {}) do f(b) end
    end
  end
end

-- Attach to the session, which block methods need, and return its view; or nil if already attached.
local function attach(s)
  if attached[s] then return end
  local r = rex.call("session.attach", { session_id = s })
  if r then attached[s] = true; cli[r.client_id] = true; return r.view end
end

-- The session's view.
local function view(s)
  local v = attach(s) or (attached[s] and rex.call("session.view", { session_id = s }))
  if v then blocks(v, function(b) if b.creator_name == TERMINAL then labels[b.block_id] = b.label or "" end end) end
  return v
end

local function flush()
  flushing = nil
  for s in pairs(dirty) do
    dirty[s] = nil
    local want = panes[s]
    local v = want and view(s)
    if v then
      local here, gone = {}, {}
      blocks(v, function(b) here[b.block_id] = true end)
      for b in pairs(want) do
        if here[b] then sized[b] = s else gone[#gone + 1] = b end
      end
      emit{ session = s, view = v, gone = gone }
    end
  end
  for b, s in pairs(sized) do
    sized[b] = nil
    if panes[s] and panes[s][b] then
      local z = rex.call("block.method", { session_id = s, block_id = b, method = "size" })
      if z then emit{ block = b, size = z } end
    end
  end
end

-- Read the session's view, and the sizes of its panels, or with `b`, that panel's size alone, once the events
-- already queued are handled.
local function touch(s, b)
  if not panes[s] then return end
  if b then
    if not panes[s][b] then return end
    sized[b] = s
  else
    dirty[s] = true
  end
  flushing = flushing or rex.after(0, flush)
end

local function title(s, b, t)
  titled[b] = nil
  if marks(t) then
    if labels[b] == nil then view(s) end
    if labels[b] == nil then return end
    if claims(labels[b]) then
      marked[b] = s
      emit{ mark = { session = s, block = b, title = t, label = labels[b] } }
    else
      titled[b] = { s, t }
    end
  elseif marked[b] then
    marked[b] = nil
    emit{ unmark = b }
  end
end

rex.on("session_view_changed", function(ctx)
  local s = ctx.session_id
  touch(s)
  -- A label can come to claim a marked pane after its title is set.
  local waiting = {}
  for b, e in pairs(titled) do if e[1] == s then waiting[b] = e[2] end end
  if next(waiting) then
    view(s)
    for b, t in pairs(waiting) do title(s, b, t) end
  end
end)
rex.on("terminal.size_changed", function(ctx) touch(ctx.session_id, ctx.block_id) end)
rex.on("block_owner_changed", function(ctx, ev) touch(ctx.session_id, ev.block_id) end)
-- A client attaching to a session or leaving it can change which panes show, unless it is a CLI client. A session's
-- events and the server's reach the script separately, so a client's own client_joined may come just after its
-- client_connected: each is judged a moment later.
local clients, judging = {}, nil
for _, e in ipairs{ "client_connected", "client_disconnected", "client_connection_changed" } do
  rex.on(e, function(ctx, ev)
    clients[#clients + 1] = { ev.client_id, ctx.session_id }
    judging = judging or rex.after(0.2, function()
      judging = nil
      local now = clients
      clients = {}
      for _, e in ipairs(now) do
        if not cli[e[1]] then touch(e[2]) end
      end
    end)
  end)
end
rex.on("client_joined", function(_, ev)
  local c = ev.client or {}
  if (c.info or {}).kind == "cli" then cli[c.client_id] = true end
end)
-- A CLI client is forgotten one resync after it leaves, once its last session events are judged.
local left, forget = {}, {}
rex.on("client_left", function(_, ev) if cli[ev.client_id] then left[ev.client_id] = true end end)
rex.on("terminal.title_changed", function(ctx, ev) title(ctx.session_id, ctx.block_id, ev.title) end)
rex.on("block_closed", function(_, ev) marked[ev.block_id] = nil; titled[ev.block_id] = nil; labels[ev.block_id] = nil end)
rex.on("session_destroyed", function(_, ev)
  local s = ev.session_id
  attached[s] = nil
  if panes[s] then
    local gone = {}
    for b in pairs(panes[s]) do gone[#gone + 1] = b end
    emit{ session = s, gone = gone }
  end
end)

local function method(r, name, args)
  attach(r.session)
  return rex.call("block.method", { session_id = r.session, block_id = r.block, method = name, args = args })
end

local requests = {
  -- {session: [block, ...]}: the panels RexWeb holds on this server.
  panels = function(all)
    local was = panes
    panes = {}
    for s, bs in pairs(all) do
      panes[s] = {}
      for _, b in ipairs(bs) do
        panes[s][b] = true
        if not was[s] then touch(s) elseif not was[s][b] then touch(s, b) end
      end
    end
  end,
  zoom = function(r) rex.call("session.zoom_block", { session_id = r.session, block_id = r.block }) end,
  close = function(r) rex.call("block.close", { session_id = r.session, block_id = r.block }) end,
  label = function(r) rex.call("session.set_block_label", { session_id = r.session, block_id = r.block, label = r.label }) end,
  -- Focus the block, then, with `direction`, its neighbour that way.
  focus = function(r)
    rex.call("session.focus_block", { session_id = r.session, block_id = r.block })
    if r.direction then rex.call("session.focus_direction", { session_id = r.session, direction = r.direction }) end
  end,
  -- Ask each Mac Rex app attached to the session to perform `action`.
  perform = function(r)
    attach(r.session)
    for _, c in ipairs((rex.call("session.list_clients", { session_id = r.session }) or {}).clients or {}) do
      local i = c.info or {}
      if i.kind == "app" and i.platform == "macos" then
        rex.call("client.perform", { client_id = c.client_id, action = r.action })
      end
    end
  end,
  -- Type `url` as a line into a pane, only while its title is still marked: checked just before the write, so a pane
  -- that has become a shell, as a Rex server restart leaves it, never gets a URL typed into it.
  writeback = function(r)
    local t = (method(r, "title") or {}).title or ""
    local u = t:sub(8):lower()
    if marks(t) and (u == "" or u:sub(1, 7) == "http://" or u:sub(1, 8) == "https://") then
      method(r, "write", { data = r.url .. "\n" })
    end
  end,
}

local buf = ""
local fifo = assert(rex.exec.start({ "cat", rex.args.fifo }, { detach = true, stdout = function(d)
  buf = buf .. d
  for line in buf:gmatch("([^\n]*)\n") do
    for k, r in pairs(rex.json.decode(line)) do requests[k](r) end
  end
  buf = buf:match("[^\n]*$")
end }))

-- Events cover what moves a pane; this resync covers what they may miss, ends the watcher when its server or RexWeb
-- is gone, and tells RexWeb the watcher isn't stuck in a call that never returns.
rex.every(30, function()
  if not fifo:running() or not rex.call("session.list") then rex.stop(1) end
  emit{ alive = true }
  for c in pairs(forget) do cli[c] = nil end
  forget, left = left, {}
  for s in pairs(panes) do touch(s) end
end)

local found, failed = {}, {}
for _, s in ipairs((rex.call("session.list") or rex.stop(1)).sessions or {}) do
  local id = s.session_id
  local v = view(id)
  if not v then failed[#failed + 1] = id else
    blocks(v, function(b)
      if b.creator_name ~= TERMINAL or not claims(b.label) then return end
      local r = rex.call("block.method", { session_id = id, block_id = b.block_id, method = "title" })
      if not r then failed[#failed + 1] = id
      elseif marks(r.title) then
        marked[b.block_id] = id
        found[#found + 1] = { session = id, block = b.block_id, title = r.title, label = b.label }
      end
    end)
  end
end
emit{ sync = { marks = found, failed = failed } }
