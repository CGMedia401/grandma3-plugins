--[[
===========================================================
LumiNode Monitor  //  v0.3   (CG Media & Lites)
Discover Luminex LumiNode nodes on the show network, see every DMX port
and its live source, and change a port's label, protocol and universe
from grandMA3.
===========================================================
Window layout, discovery sweep and non-blocking HTTP are adapted from
Ian Peterson's "Netron Monitor" v1.0.1 (CG copy), re-targeted at the
LumiNode web API (documented on the node at http://<ip>/api/doc).

  READ   GET /api/deviceinfo, /api/sw_version, /api/IO, /api/processblock
             /api/pipeline/processblock/{n}/sources   (Check Signal only)
  WRITE  PUT /api/IO/{id}        (only when you edit a cell or Fill)
         GET /api/identify       (only when you press Identify)

LIGHT ON THE NODE (v0.3): v0.2 polled the DMX engine continuously and the
node's output froze during use. v0.3 sends ONE request at a time, at least
0.25 s apart; only re-reads the port list every 15 s; never reads the output
buffers; and reads live signal status ONLY when you press "Check Signal".

The node is the source of truth: after a write the cell stays orange until
the node itself reports the new value.
===========================================================
--]]

local pluginName    = select(1, ...)
local componentName = select(2, ...)
local signalTable   = select(3, ...)
local my_handle     = select(4, ...)

local socket_lib = (function()
  local ok, m = pcall(require, "socket")
  if ok then return m end
  return nil
end)()
local json = (function()
  local ok, m = pcall(require, "json")
  if ok then return m end
  return nil
end)()

-- ============================================================
-- CONFIG
-- ============================================================
local YIELD_S        = 0.05   -- main loop tick
local RETRY_TICKS    = 60     -- ~3 s: retry if the node has not answered yet
local CONFIG_TICKS   = 300    -- ~15 s: re-read the port list of the selected node
local OTHER_TICKS    = 600    -- ~30 s: other nodes (online/offline only)
local GAP_TICKS      = 5      -- ~0.25 s minimum between two requests to a node
local REQ_TICKS      = 60     -- ~3 s: deadline for one HTTP request
local FAILS_OFFLINE  = 3
local PENDING_TICKS  = 160    -- ~8 s: how long a write may stay unconfirmed
local SCAN_INFLIGHT  = 64
local SCAN_CONN_TICKS= 10
local PROBE_INFLIGHT = 16
local PROBE_TICKS    = 30
local ARTPOLL_TICKS  = 50
local ARTNET_PORT    = 6454
local DEFAULT_PREFIX = "10.101.100."

local TAG = "[LumiNode] "
local function L(fmt, ...)
  local ok, s = pcall(string.format, fmt, ...)
  if not ok then s = tostring(fmt) end
  Printf("%s", TAG .. s)
end

local function sget(f)
  local ok, v = pcall(f)
  if ok then return v end
  return nil
end

local function jdecode(s)
  if not json or type(s) ~= "string" then return nil end
  local ok, v = pcall(json.decode, s)
  if ok then return v end
  return nil
end

-- ============================================================
-- COLOURS
-- ============================================================
local C_ON    = "Global.SuccessText"
local C_ERR   = "Global.AlertText"
local C_PEND  = "Global.ErrorText"
local C_OFF   = "Global.Default"
local C_DEAD  = "Global.Background"
local C_TRANS = "Global.Transparent"
local C_IDLE  = "Global.ErrorText"

local function ensure_color(name, rgba)
  local groups = sget(function() return Root().ColorTheme.ColorGroups end)
  if not groups then return nil end
  local group = sget(function() return groups['LumiNodeMonitor'] end)
  if group == nil then
    group = sget(function()
      local g = groups:Append('ColorGroup')
      g.Name = 'LumiNodeMonitor'
      return g
    end)
    if group == nil then return nil end
  end
  local color = sget(function() return group[name] end)
  if color == nil then
    color = sget(function()
      local c = group:Append('Color')
      c.Name = name
      return c
    end)
    if color == nil then return nil end
  end
  pcall(function() color.RGBA = rgba end)
  return 'LumiNodeMonitor.' .. name
end

local function setup_colors()
  C_ON   = ensure_color("On",   "008000FF") or C_ON
  C_ERR  = ensure_color("Err",  "800000FF") or C_ERR
  C_DEAD = ensure_color("Dead", "181818FF") or C_DEAD
  C_IDLE = ensure_color("Idle", "6A5300FF") or C_IDLE
end

-- ============================================================
-- IP HELPERS
-- ============================================================
local function ip_to_int(s)
  if type(s) ~= "string" then return nil end
  local a, b, c, d = s:match("^%s*(%d+)%.(%d+)%.(%d+)%.(%d+)%s*$")
  if not a then return nil end
  a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
  if a > 255 or b > 255 or c > 255 or d > 255 then return nil end
  return ((a * 256 + b) * 256 + c) * 256 + d
end

local function int_to_ip(n)
  return string.format("%d.%d.%d.%d", (n >> 24) & 255, (n >> 16) & 255, (n >> 8) & 255, n & 255)
end

local function norm_ip(s)
  local n = ip_to_int(s)
  return n and int_to_ip(n) or nil
end

local function list_interfaces()
  local out = {}
  local ifs = sget(function() return Root().Interfaces end)
  local n = ifs and sget(function() return ifs:Count() end) or 0
  for i = 1, n do
    local itf = sget(function() return ifs:Ptr(i) end)
    if itf and sget(function() return itf.AllowedForDMX end) ~= false then
      local m = sget(function() return itf:Count() end) or 0
      for j = 1, m do
        local e  = sget(function() return itf:Ptr(j) end)
        local ip = e and sget(function() return e.IP end)
        if type(ip) == "string" and ip_to_int(ip) and ip ~= "0.0.0.0" and not ip:match("^127%.") then
          out[#out + 1] = { ip = ip, mask = sget(function() return e.Mask end) or "255.255.255.0" }
        end
      end
    end
  end
  return out
end

-- ============================================================
-- PERSISTENCE (node list only; port settings always come from the node)
-- ============================================================
local function cfg_path()
  local ok, rdir = false, nil
  if type(GetPath) == "function" then ok, rdir = pcall(GetPath, "resource") end
  local base = (ok and type(rdir) == "string" and rdir) or "."
  return base .. "/luminode_devices.lua"
end

local function save_devices(devs)
  local t = { "return {\n" }
  for _, d in ipairs(devs) do
    t[#t + 1] = string.format("  { ip=%q, name=%q },\n", d.ip, d.name or d.ip)
  end
  t[#t + 1] = "}\n"
  local f, e = io.open(cfg_path(), "w")
  if not f then L("cannot save node list: %s", tostring(e)); return end
  f:write(table.concat(t)); f:close()
end

local function new_device(ip, name)
  return {
    ip = ip, name = name or ip, online = false, fails = 0,
    info = nil, ver = nil, ios = nil, blocks = nil, src = {}, checked = nil,
    q = {}, reqs = {}, t = 100000, gap = 0, pending = {},
  }
end

local function load_devices()
  local f = io.open(cfg_path(), "r")
  if not f then return {} end
  local src = f:read("*a"); f:close()
  local fn = load(src, "luminode_devices", "t", {})
  local ok, data = pcall(fn or function() return nil end)
  local out = {}
  if ok and type(data) == "table" then
    for _, r in ipairs(data) do
      if type(r) == "table" and norm_ip(r.ip) then out[#out + 1] = new_device(norm_ip(r.ip), r.name) end
    end
  end
  return out
end

-- ============================================================
-- NON-BLOCKING HTTP (one state machine per request, stepped once per tick)
-- ============================================================
local function http_new(ip, method, path, body, sock, max_ticks)
  local req = {
    ip = ip, state = "connect", buf = {}, ticks = 0, sock = sock, max_ticks = max_ticks or REQ_TICKS,
    data = string.format("%s %s HTTP/1.1\r\nHost: %s\r\nAccept: application/json\r\nConnection: close\r\n", method, path, ip),
  }
  if body then
    req.data = req.data .. "Content-Type: application/json\r\nContent-Length: " .. #body .. "\r\n\r\n" .. body
  else
    req.data = req.data .. "\r\n"
  end
  req.sent = 0
  if not sock then
    if not socket_lib then req.state = "fail"; req.err = "no socket library"; return req end
    local s = socket_lib.tcp()
    if not s then req.state = "fail"; req.err = "tcp() failed"; return req end
    s:settimeout(0)
    pcall(function() s:connect(ip, 80) end)
    req.sock = s
  else
    req.state = "send"
  end
  return req
end

local function http_close(req)
  if req and req.sock then pcall(function() req.sock:close() end); req.sock = nil end
end

local function dechunk(s)
  local out, i = {}, 1
  while true do
    local a, b, hex = s:find("^%s*(%x+)[^\r\n]*\r\n", i)
    if not a then break end
    local n = tonumber(hex, 16)
    if n == 0 then break end
    out[#out + 1] = s:sub(b + 1, b + n)
    i = b + n + 1
  end
  return table.concat(out)
end

local function http_finish(req)
  local raw = table.concat(req.buf)
  local status = tonumber(raw:match("^HTTP/%d%.%d%s+(%d+)"))
  local hdr_end = raw:find("\r\n\r\n", 1, true)
  local head = hdr_end and raw:sub(1, hdr_end):lower() or ""
  req.status = status
  req.body = hdr_end and raw:sub(hdr_end + 4) or ""
  if head:find("transfer%-encoding:%s*chunked") then req.body = dechunk(req.body) end
  req.state = (status and status >= 200 and status < 300) and "done" or "fail"
  if req.state == "fail" then req.err = "HTTP " .. tostring(status) end
  http_close(req)
end

local function http_step(req)
  if req.state == "done" or req.state == "fail" then return true end
  req.ticks = req.ticks + 1
  if req.ticks > req.max_ticks then
    req.err = "timeout (" .. req.state .. ")"; req.state = "fail"; http_close(req); return true
  end
  local s = req.sock
  if req.state == "connect" then
    local ok, peer = pcall(function() return s:getpeername() end)
    if ok and peer then req.state = "send" else return false end
  end
  if req.state == "send" then
    local i, e, partial = s:send(req.data, req.sent + 1)
    local n = i or partial or req.sent
    req.sent = n
    if e and e ~= "timeout" then req.state = "fail"; req.err = "send: " .. e; http_close(req); return true end
    if req.sent >= #req.data then req.state = "recv" else return false end
  end
  if req.state == "recv" then
    for _ = 1, 16 do
      local chunk, e, partial = s:receive(8192)
      local got = chunk or partial
      if got and #got > 0 then req.buf[#req.buf + 1] = got end
      if e == "closed" then http_finish(req); return true end
      if e == "timeout" or not chunk then break end
    end
    local raw = table.concat(req.buf)
    local he = raw:find("\r\n\r\n", 1, true)
    if he then
      local cl = tonumber(raw:sub(1, he):match("[Cc]ontent%-[Ll]ength:%s*(%d+)"))
      if cl and #raw - (he + 3) >= cl then req.buf = { raw }; http_finish(req); return true end
    end
  end
  return false
end

-- ============================================================
-- NODE MODEL
-- ============================================================
local dash, app       -- forward

local function io_by_id(dev, id)
  for _, io_ in ipairs(dev.ios or {}) do
    if io_.id == id then return io_ end
  end
  return nil
end

local function sorted_inputs(block)
  local keys, out = {}, {}
  for k in pairs(block.inputs or {}) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return (tonumber(a) or 0) < (tonumber(b) or 0) end)
  for _, k in ipairs(keys) do out[#out + 1] = { slot = tonumber(k) or 0, id = block.inputs[k] } end
  return out
end

local function block_for_output(dev, id)
  for _, b in ipairs(dev.blocks or {}) do
    for _, out_id in pairs(b.outputs or {}) do
      if out_id == id then return b end
    end
  end
  return nil
end

local function block_uses_input(block, id)
  for _, in_id in pairs(block.inputs or {}) do
    if in_id == id then return true end
  end
  return false
end

-- The physical DMX ports, in order: { io = <dmx IO>, block = <engine or nil>, inputs = {...} }
local function port_list(dev)
  local out = {}
  for _, io_ in ipairs(dev.ios or {}) do
    if io_.io_class == "dmx" then out[#out + 1] = { io = io_ } end
  end
  table.sort(out, function(a, b) return (a.io.port_number or 0) < (b.io.port_number or 0) end)
  for _, p in ipairs(out) do
    local b
    if p.io.io_type == "output" then
      b = block_for_output(dev, p.io.id)
    else
      for _, blk in ipairs(dev.blocks or {}) do
        if block_uses_input(blk, p.io.id) then b = blk break end
      end
    end
    p.block = b
    p.inputs = (b and p.io.io_type == "output") and sorted_inputs(b) or {}
  end
  return out
end

-- which port numbers are fed by this input IO?
local function ports_using(dev, input_id)
  local out = {}
  for i, p in ipairs(port_list(dev)) do
    for _, inp in ipairs(p.inputs) do
      if inp.id == input_id then out[#out + 1] = i break end
    end
  end
  return out
end

local function proto_name(io_)
  if not io_ then return "-" end
  local c = io_.io_class
  if c == "sacn" then return "sACN" end
  if c == "artnet" then return "Art-Net" end
  if c == "internal" then return "Engine " .. ((io_.pb_number or 0) + 1) end
  if c == "dmx" then return "DMX " .. ((io_.port_number or 0) + 1) end
  return tostring(c)
end

local function is_network(io_)
  return io_ ~= nil and (io_.io_class == "sacn" or io_.io_class == "artnet")
end

local function universe_limits(class)
  if class == "artnet" then return 0, 32767 end
  return 1, 63999
end

-- ============================================================
-- POLLING
-- ============================================================
local function enqueue(dev, method, path, body, cb)
  dev.q[#dev.q + 1] = { method = method, path = path, body = body, cb = cb }
end

local function set_online(dev, on)
  if dev.online ~= on then
    dev.online = on
    L("%s (%s) is %s", dev.name, dev.ip, on and "ONLINE" or "OFFLINE")
    dash.dirty = true; dash.list_dirty = true
  end
end

local function get_json(dev, path, fn)
  enqueue(dev, "GET", path, nil, function(d, r)
    local t = jdecode(r.body)
    if t ~= nil then fn(d, t); dash.dirty = true end
  end)
end

local function confirm_pending(dev)
  for key, pend in pairs(dev.pending) do
    local io_ = io_by_id(dev, key)
    if io_ then
      local match = true
      for k, v in pairs(pend.want) do
        if tostring(io_[k]) ~= tostring(v) then match = false end
      end
      if match then dev.pending[key] = nil; L("%s change confirmed by node (IO %s)", dev.name, tostring(key)) end
    end
  end
end

local function poll_info(dev)
  get_json(dev, "/api/deviceinfo", function(d, t)
    d.info = t
    if (d.name == d.ip or d.name == "") and t.long_name then d.name = t.long_name; dash.list_dirty = true; save_devices(dash.devices) end
  end)
  get_json(dev, "/api/sw_version", function(d, t) d.ver = t end)
end

local function poll_config(dev, full)
  get_json(dev, "/api/IO", function(d, t) d.ios = t; confirm_pending(d) end)
  if full or not dev.blocks then
    get_json(dev, "/api/processblock", function(d, t) d.blocks = t end)
  end
end

-- Live source status: ONLY when the user asks ("Check Signal"), once per port.
local function check_signal(dev)
  for _, p in ipairs(port_list(dev)) do
    local b = p.block
    if b and p.io.io_type == "output" then
      local id = b.id
      get_json(dev, "/api/pipeline/processblock/" .. id .. "/sources", function(d, t)
        d.src[id] = t
        d.checked = os.date("%H:%M:%S")
      end)
    end
  end
end

local function dev_tick(dev, is_sel)
  dev.t = dev.t + 1
  dev.gap = dev.gap + 1
  for key, pend in pairs(dev.pending) do
    pend.ticks = pend.ticks + 1
    if pend.ticks > PENDING_TICKS then
      dev.pending[key] = nil
      dash.dirty = true
      app.warn = { title = "Not confirmed",
                   msg = dev.name .. " did not confirm the change.\nPress Refresh to see what the node reports." }
    end
  end

  -- finish the request in flight
  local r = dev.reqs[1]
  if r then
    if not http_step(r) then return end
    dev.reqs = {}
    dev.gap = 0
    local job = r.job
    if r.state == "done" then
      dev.fails = 0
      set_online(dev, true)
      if job.cb then
        local ok, e = pcall(job.cb, dev, r)
        if not ok then L("reply handling failed (%s): %s", job.path, tostring(e)) end
      end
    else
      if job.method == "PUT" then
        app.warn = { title = "Write failed",
                     msg = string.format("%s %s\n%s\n%s", dev.ip, job.path, tostring(r.err), tostring(r.body or ""):sub(1, 200)) }
      end
      L("%s %s %s failed: %s", dev.ip, job.method, job.path, tostring(r.err))
      -- an HTTP error status still means the node is there
      if r.status == nil then
        dev.fails = dev.fails + 1
        if dev.fails >= FAILS_OFFLINE then set_online(dev, false) end
        -- a struggling node gets no backlog: drop the queued reads
        local keep = {}
        for _, j in ipairs(dev.q) do if j.method == "PUT" then keep[#keep + 1] = j end end
        dev.q = keep
      end
    end
    return
  end

  -- schedule the next read only when nothing is waiting
  if #dev.q == 0 then
    if is_sel then
      if dev.ios == nil or dev.info == nil or dev.blocks == nil then
        if dev.t >= RETRY_TICKS then dev.t = 0; poll_info(dev); poll_config(dev, true) end
      elseif dev.t >= CONFIG_TICKS then
        dev.t = 0
        poll_config(dev, false)
      end
    elseif dev.t >= OTHER_TICKS then
      dev.t = 0
      poll_info(dev)
    end
  end

  -- start the next one, never closer together than GAP_TICKS
  if #dev.q > 0 and dev.gap >= GAP_TICKS then
    local nxt = table.remove(dev.q, 1)
    local req = http_new(dev.ip, nxt.method, nxt.path, nxt.body)
    req.job = nxt
    dev.reqs = { req }
  end
end

-- ============================================================
-- WRITES
-- ============================================================
local function copy_io(io_, changes)
  local body = {}
  for k, v in pairs(io_) do
    if k ~= "id" and k ~= "duplicate_ios" then body[k] = v end
  end
  for k, v in pairs(changes) do body[k] = v end
  return body
end

local function write_io(dev, io_, body, want)
  if not json then return end
  local text = json.encode(body)
  L("%s PUT /api/IO/%d %s", dev.name, io_.id, text)
  dev.pending[io_.id] = { want = want, ticks = 0 }
  dev.q = {}
  enqueue(dev, "PUT", "/api/IO/" .. io_.id, text, nil)
  poll_config(dev, true)
  dash.dirty = true
end

-- several writes in one go (Fill): queue them all, then re-read once
local function write_many(dev, list)
  dev.q = {}
  for _, w in ipairs(list) do
    local text = json.encode(w.body)
    L("%s PUT /api/IO/%d %s", dev.name, w.io.id, text)
    dev.pending[w.io.id] = { want = w.want, ticks = 0 }
    enqueue(dev, "PUT", "/api/IO/" .. w.io.id, text, nil)
  end
  poll_config(dev, true)
  dash.dirty = true
end

local function protocol_body(io_, class, universe)
  local body = {
    io_class = class, io_type = "input", name = io_.name or "", universe = universe,
    source_ip = io_.source_ip or "0.0.0.0", group = io_.group or 0,
  }
  if io_.take_own_ip ~= nil then body.take_own_ip = io_.take_own_ip end
  if class == "sacn" then body.per_channel_priority = io_.per_channel_priority == true end
  return body
end

-- ============================================================
-- DISCOVERY
-- ============================================================
local function artpoll_packet()
  return "Art-Net\0" .. string.pack("<I2", 0x2000) .. string.pack(">I2", 14) .. string.char(0x02, 0x00)
end

local function parse_artpoll_reply(d)
  if #d < 44 or d:sub(1, 8) ~= "Art-Net\0" then return nil end
  if string.unpack("<I2", d, 9) ~= 0x2100 then return nil end
  local ip = string.format("%d.%d.%d.%d", d:byte(11), d:byte(12), d:byte(13), d:byte(14))
  local long = (#d >= 107) and d:sub(45, 108):match("^[^%z]*") or ""
  return ip, long
end

local function scan_hosts()
  local seen, hosts, seeds, bcast, self_ip = {}, {}, {}, {}, {}
  for _, itf in ipairs(list_interfaces()) do
    seeds[#seeds + 1] = itf.ip
    self_ip[itf.ip] = true
    local ii, mi = ip_to_int(itf.ip), ip_to_int(itf.mask)
    if ii and mi then bcast[int_to_ip((ii & mi) | (~mi & 0xFFFFFFFF))] = true end
  end
  for _, d in ipairs(dash.devices) do seeds[#seeds + 1] = d.ip end
  if socket_lib and socket_lib.dns then
    local h = sget(function() return socket_lib.dns.gethostname() end)
    local ip = h and sget(function() return socket_lib.dns.toip(h) end)
    if ip and ip_to_int(ip) and not ip:match("^127%.") then seeds[#seeds + 1] = ip end
  end
  seeds[#seeds + 1] = DEFAULT_PREFIX .. "0"
  for _, s in ipairs(seeds) do
    local base = ip_to_int(s) & 0xFFFFFF00
    for h = 1, 254 do
      local ip = int_to_ip(base + h)
      if not seen[ip] and not self_ip[ip] then seen[ip] = true; hosts[#hosts + 1] = ip end
    end
  end
  return hosts, bcast
end

local function scan_start()
  if not socket_lib then app.warn = { title = "No network", msg = "require('socket') failed on this console." }; return end
  local hosts, bcast = scan_hosts()
  local sc = { hosts = hosts, next_host = 1, total = #hosts, conns = {}, probes = {}, probe_q = {},
               queued = {}, found = {}, ticks = 0, udp = nil }
  local udp = sget(function() return socket_lib.udp() end)
  if udp then
    pcall(function() udp:setoption("reuseaddr", true) end)
    pcall(function() udp:setoption("reuseport", true) end)
    pcall(function() udp:setoption("broadcast", true) end)
    local ok, e = udp:setsockname("*", ARTNET_PORT)
    if ok then
      udp:settimeout(0)
      sc.udp = udp
      local pkt = artpoll_packet()
      bcast["255.255.255.255"] = true
      bcast["2.255.255.255"] = true
      bcast["10.255.255.255"] = true
      for ip in pairs(bcast) do pcall(function() udp:sendto(pkt, ip, ARTNET_PORT) end) end
      for _, d in ipairs(dash.devices) do pcall(function() udp:sendto(pkt, d.ip, ARTNET_PORT) end) end
    else
      L("scan: UDP %d busy (%s) - using the HTTP sweep only", ARTNET_PORT, tostring(e))
      pcall(function() udp:close() end)
    end
  end
  L("scan: sweeping %d host(s) on port 80", #hosts)
  app.scan = sc
  dash.dirty = true
end

local function scan_queue_probe(sc, ip, sock)
  if sc.queued[ip] then if sock then pcall(function() sock:close() end) end; return end
  sc.queued[ip] = true
  sc.probe_q[#sc.probe_q + 1] = { ip = ip, sock = sock }
end

local function scan_close(sc)
  for _, c in ipairs(sc.conns) do pcall(function() c.sock:close() end) end
  for _, p in ipairs(sc.probes) do http_close(p) end
  for _, p in ipairs(sc.probe_q) do if p.sock then pcall(function() p.sock:close() end) end end
  if sc.udp then pcall(function() sc.udp:close() end) end
  sc.conns, sc.probes, sc.probe_q, sc.udp = {}, {}, {}, nil
end

local function scan_tick()
  local sc = app.scan
  if not sc then return end
  sc.ticks = sc.ticks + 1
  if sc.udp then
    for _ = 1, 64 do
      local d, ip = sc.udp:receivefrom()
      if not d then break end
      local node_ip, long = parse_artpoll_reply(d)
      if node_ip then
        node_ip = (node_ip ~= "0.0.0.0") and node_ip or ip
        L("scan: Art-Net reply %s '%s'", node_ip, long or "")
        scan_queue_probe(sc, node_ip, nil)
      end
    end
    if sc.ticks > ARTPOLL_TICKS then pcall(function() sc.udp:close() end); sc.udp = nil end
  end
  while #sc.conns < SCAN_INFLIGHT and sc.next_host <= sc.total do
    local ip = sc.hosts[sc.next_host]; sc.next_host = sc.next_host + 1
    if not sc.queued[ip] then
      local s = socket_lib.tcp()
      if s then
        s:settimeout(0)
        pcall(function() s:connect(ip, 80) end)
        sc.conns[#sc.conns + 1] = { ip = ip, sock = s, ticks = 0 }
      end
    end
  end
  local keep = {}
  for _, c in ipairs(sc.conns) do
    c.ticks = c.ticks + 1
    local ok, peer = pcall(function() return c.sock:getpeername() end)
    if ok and peer then
      scan_queue_probe(sc, c.ip, c.sock)
    elseif c.ticks > SCAN_CONN_TICKS then
      pcall(function() c.sock:close() end)
    else
      keep[#keep + 1] = c
    end
  end
  sc.conns = keep
  while #sc.probes < PROBE_INFLIGHT and #sc.probe_q > 0 do
    local p = table.remove(sc.probe_q, 1)
    sc.probes[#sc.probes + 1] = http_new(p.ip, "GET", "/api/deviceinfo", nil, p.sock, PROBE_TICKS)
  end
  local pk = {}
  for _, r in ipairs(sc.probes) do
    if http_step(r) then
      local t = (r.state == "done") and jdecode(r.body) or nil
      if type(t) == "table" and type(t.type) == "string" and t.type:find("^Lumi") then
        sc.found[#sc.found + 1] = { ip = r.ip, name = t.long_name or t.type, info = t }
        L("scan: found %s '%s' at %s", t.type, tostring(t.long_name), r.ip)
      end
    else
      pk[#pk + 1] = r
    end
  end
  sc.probes = pk
  local pct = sc.total > 0 and math.floor((sc.next_host - 1) * 100 / sc.total) or 100
  if #sc.probes > 0 or #sc.probe_q > 0 then pct = math.min(pct, 99) end
  if pct ~= sc.pct then sc.pct = pct; dash.scan_dirty = true end
  if sc.next_host > sc.total and #sc.conns == 0 and #sc.probes == 0 and #sc.probe_q == 0 and not sc.udp then
    scan_close(sc)
    local added = 0
    for _, f in ipairs(sc.found) do
      local have = false
      for _, d in ipairs(dash.devices) do if d.ip == f.ip then have = true end end
      if not have then
        local d = new_device(f.ip, f.name)
        d.info = f.info
        dash.devices[#dash.devices + 1] = d
        added = added + 1
      end
    end
    if added > 0 then save_devices(dash.devices) end
    app.scan = nil
    app.warn = { title = "Discover", msg = string.format("Found %d LumiNode(s), %d new.", #sc.found, added) }
    dash.list_dirty = true; dash.dirty = true; dash.scan_dirty = true
    if dash.sel == 0 and #dash.devices > 0 then dash.sel = 1 end
  end
end

local function scan_cancel()
  if app.scan then scan_close(app.scan); app.scan = nil; L("scan: cancelled") end
  dash.scan_dirty = true
end

-- ============================================================
-- LAYOUT  (same geometry as Netron Monitor)
-- ============================================================
local WIN_W, WIN_H = 1000, 626
local INNER_H = WIN_H - 60
local BTN_H, LBL_H = 40, 26
local LEFT_W = 168
local RX = 200
local RW = WIN_W - RX - 50
local SB_DISC_Y = INNER_H - 30 - BTN_H
local SB_ADD_Y  = SB_DISC_Y - BTN_H - 8
local LIST_Y    = 10
local DEV_ROW   = 46
local DEV_PER_PAGE = math.floor((SB_ADD_Y - 8 - LIST_Y) / DEV_ROW)

local COLS = {
  { key = "port",  title = "Port",     x = 0,   w = 64  },
  { key = "label", title = "Label",    x = 70,  w = 140 },
  { key = "mode",  title = "Mode",     x = 216, w = 90  },
  { key = "proto", title = "Protocol", x = 312, w = 96  },
  { key = "univ",  title = "Universe", x = 414, w = 90  },
  { key = "stat",  title = "Status",   x = 510, w = RW - 510 },
}
local TABLE_Y = 132

dash = {
  devices = {}, sel = 0, page = 0,
  base = nil, left = nil, right = nil,
  dev_of = {}, act_of = {}, cells = {},
  dirty = false, list_dirty = false, scan_dirty = false,
}
app = { done = false, actions = {}, scan = nil, warn = nil }

local function add(parent, class, cfg)
  local child
  local ok, e = pcall(function()
    child = parent:Append(class)
    if cfg then cfg(child) end
  end)
  if not ok then L("append %s failed: %s", class, tostring(e)) end
  return child
end

local function label(host, x, y, w, h, text, color, bg)
  return add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = x, y, w, h or LBL_H
    o.Text = text or ""
    pcall(function() o.BackColor = bg or C_TRANS; o.Interactive = false end)
    if color then pcall(function() o.TextColor = color end) end
  end)
end

local function button(host, x, y, w, h, text, action, bg)
  local b = add(host, "Button", function(o)
    o.X, o.Y, o.W, o.H = x, y, w, h or BTN_H
    o.Text = text or ""
    o.PluginComponent = my_handle
    o.Clicked = "OnAction"
    if bg then pcall(function() o.BackColor = bg end) end
  end)
  if b and action then dash.act_of[tostring(b)] = action end
  return b
end

local function set_cell(o, text, bg, fg)
  if not o then return end
  pcall(function()
    if o.Text ~= text then o.Text = text end
    o.BackColor = bg or C_OFF
    o.TextColor = fg or "Global.Text"
  end)
end

local function build_left()
  local lh = dash.left
  if not lh then return end
  pcall(function() lh:ClearUIChildren() end)
  local n = #dash.devices
  local pages = math.max(1, math.ceil(n / DEV_PER_PAGE))
  dash.page = math.min(math.max(0, dash.page), pages - 1)
  local first = dash.page * DEV_PER_PAGE + 1
  local last = math.min(n, first + DEV_PER_PAGE - 1)
  for i = first, last do
    local d = dash.devices[i]
    local y = LIST_Y + (i - first) * DEV_ROW
    label(lh, 12, y, 8, BTN_H, "", nil, d.online and C_ON or C_ERR)
    local b = button(lh, 24, y, LEFT_W - 12, BTN_H, d.name .. "\n" .. d.ip, { kind = "select", i = i },
                     i == dash.sel and C_OFF or C_DEAD)
    if b and not d.online then pcall(function() b.TextColor = "Global.LabelText" end) end
  end
  if pages > 1 then
    local py = SB_ADD_Y - BTN_H - 8
    button(lh, 12, py, 54, BTN_H, "<", { kind = "page", d = -1 })
    label(lh, 66, py + 7, 60, LBL_H, string.format("%d/%d", dash.page + 1, pages))
    button(lh, 126, py, 54, BTN_H, ">", { kind = "page", d = 1 })
  end
  dash.list_dirty = false
end

local function scan_text()
  local sc = app.scan
  if sc then return string.format("Scanning %d%%  (tap to stop)", sc.pct or 0) end
  return "Discover"
end

local function update_scan_button()
  if dash.scan_btn then pcall(function() dash.scan_btn.Text = scan_text() end) end
  if dash.scan_fill then
    local pct = app.scan and (app.scan.pct or 0) or 0
    pcall(function() dash.scan_fill.W = math.max(0, math.floor(pct / 100 * LEFT_W)) end)
  end
  dash.scan_dirty = false
end

local function port_cells(dev, idx, p)
  local c = {}
  local first = p.inputs[1] and io_by_id(dev, p.inputs[1].id) or nil
  local extra = #p.inputs > 1 and (" +" .. (#p.inputs - 1)) or ""
  local label_text = p.io.name or ""
  c.port  = { "Port " .. idx }
  c.label = { label_text, nil, nil, true }
  if p.io.io_type ~= "output" then
    c.mode = { "DMX In" }
  elseif p.block and p.block.mode and p.block.mode ~= "REROUTE" then
    c.mode = { tostring(p.block.mode) }
  else
    c.mode = { "Output" }
  end
  if first then
    local editable = is_network(first)
    c.proto = { proto_name(first) .. extra, editable and C_OFF or C_DEAD, nil, editable }
    c.univ  = { editable and tostring(first.universe) or "-", editable and C_OFF or C_DEAD, nil, editable }
    local pend = dev.pending[first.id]
    if pend then
      if pend.want.universe ~= nil then c.univ[2], c.univ[3] = C_PEND, "Global.Background" end
      if pend.want.io_class ~= nil then c.proto[2], c.proto[3] = C_PEND, "Global.Background" end
    end
  else
    c.proto = { "-", C_DEAD }
    c.univ  = { "-", C_DEAD }
  end
  if dev.pending[p.io.id] then c.label[2], c.label[3] = C_PEND, "Global.Background" end

  -- status from the engine that drives this port
  local text, bg = "-", C_DEAD
  if p.io.io_type == "output" then
    if not p.block or #p.inputs == 0 then
      text = "Not patched"
    else
      local src = dev.src[p.block.id]
      if not src then
        text = "not checked"
      else
        local live = nil
        for _, inp in ipairs(p.inputs) do
          local s = src.inputs and src.inputs[inp.slot + 1]
          if type(s) == "table" and s.active then live = s break end
        end
        if live then
          text = "LIVE  pri " .. tostring(live.priority)
          if live.source_ip and live.source_ip ~= "0.0.0.0" then text = text .. "  " .. live.source_ip end
          bg = C_ON
        else
          text = "No signal"
          bg = C_IDLE
        end
      end
    end
  end
  if not dev.online then bg = C_DEAD end
  c.stat = { text, bg }
  return c
end

local function header_text(dev)
  local i, v = dev.info or {}, dev.ver or {}
  local parts = {}
  if i.type then parts[#parts + 1] = i.type end
  parts[#parts + 1] = dev.ip
  if v.current then parts[#parts + 1] = "FW " .. v.current end
  if i.mac_address then parts[#parts + 1] = i.mac_address end
  if dev.checked then parts[#parts + 1] = "signal at " .. dev.checked end
  return table.concat(parts, "   |   ")
end

local function build_right()
  local rh = dash.right
  if not rh then return end
  pcall(function() rh:ClearUIChildren() end)
  dash.cells = {}
  local dev = dash.devices[dash.sel]
  if not dev then
    label(rh, RX, 200, RW, LBL_H, "No LumiNodes yet - tap Discover, or + to add one by IP.", "Global.LabelText")
    dash.shape = nil
    return
  end
  dash.hdr_name = label(rh, RX, 10, RW - 150, 32, dev.name)
  dash.hdr_state = label(rh, RX + RW - 140, 10, 140, 32, dev.online and "ONLINE" or "OFFLINE", nil,
                         dev.online and C_ON or C_ERR)
  dash.hdr_info = label(rh, RX, 46, RW, LBL_H, header_text(dev), "Global.LabelText")
  local bw = math.floor((RW - 5 * 8) / 6)
  button(rh, RX,                 80, bw, BTN_H, "Check Signal", { kind = "signal" })
  button(rh, RX + (bw + 8),      80, bw, BTN_H, "Fill...",      { kind = "fill" })
  button(rh, RX + 2 * (bw + 8),  80, bw, BTN_H, "Identify",     { kind = "identify" })
  button(rh, RX + 3 * (bw + 8),  80, bw, BTN_H, "Rename",       { kind = "rename" })
  button(rh, RX + 4 * (bw + 8),  80, bw, BTN_H, "Change IP...", { kind = "ip" })
  button(rh, RX + 5 * (bw + 8),  80, bw, BTN_H, "Refresh",      { kind = "refresh" })
  for _, col in ipairs(COLS) do
    label(rh, RX + col.x, TABLE_Y, col.w, LBL_H, col.title, "Global.LabelText")
  end
  local ports = dev.blocks and port_list(dev) or {}
  local n = #ports
  if n == 0 then
    label(rh, RX, TABLE_Y + 40, RW, LBL_H,
          dev.online and "Reading ports..." or "Waiting for the node to answer on " .. dev.ip .. " ...",
          "Global.LabelText")
    dash.shape = dev.ip .. "|0"
    return
  end
  local avail = INNER_H - 30 - (TABLE_Y + 32)
  local row = math.min(BTN_H + 6, math.floor(avail / n))
  local h = math.max(24, row - 6)
  for idx = 1, n do
    local y = TABLE_Y + 32 + (idx - 1) * row
    local c = port_cells(dev, idx, ports[idx])
    local cells = {}
    for _, col in ipairs(COLS) do
      local v = c[col.key]
      local editable = v[4] == true
      local o
      if editable then
        o = button(rh, RX + col.x, y, col.w, h, v[1], { kind = col.key, idx = idx }, v[2] or C_OFF)
      else
        o = label(rh, RX + col.x, y, col.w, h, v[1], nil, v[2] or C_DEAD)
      end
      set_cell(o, v[1], v[2] or (editable and C_OFF or C_DEAD), v[3])
      cells[col.key] = { obj = o, editable = editable }
    end
    dash.cells[idx] = cells
  end
  dash.shape = dev.ip .. "|" .. n
end

local function refresh_right()
  local dev = dash.devices[dash.sel]
  local ports = (dev and dev.blocks) and port_list(dev) or {}
  local n = #ports
  local shape = dev and (dev.ip .. "|" .. n) or nil
  if shape ~= dash.shape then build_right(); dash.dirty = false; return end
  if not dev then dash.dirty = false; return end
  pcall(function()
    dash.hdr_name.Text = dev.name
    dash.hdr_state.Text = dev.online and "ONLINE" or "OFFLINE"
    dash.hdr_state.BackColor = dev.online and C_ON or C_ERR
    dash.hdr_info.Text = header_text(dev)
  end)
  for idx = 1, n do
    local c = port_cells(dev, idx, ports[idx])
    local cells = dash.cells[idx]
    if cells then
      for _, col in ipairs(COLS) do
        local v, cell = c[col.key], cells[col.key]
        if (v[4] == true) ~= cell.editable then build_right(); dash.dirty = false; return end
        set_cell(cell.obj, v[1], v[2] or (cell.editable and C_OFF or C_DEAD), v[3])
      end
    end
  end
  dash.dirty = false
end

local function base_alive()
  local ok, v = pcall(function() return dash.base.W end)
  return ok and v ~= nil
end

local function build(display)
  local overlay = display.ScreenOverlay
  if not overlay then L("no ScreenOverlay"); return false end
  pcall(function() overlay:ClearUIChildren() end)
  dash.act_of = {}
  local base = overlay:Append("BaseInput")
  if not base then return false end
  dash.base = base
  base.W, base.H = WIN_W, WIN_H
  pcall(function() base.Columns = 1; base.Rows = 2 end)
  pcall(function() base[1][1].SizePolicy = "Fixed"; base[1][1].Size = "60" end)
  pcall(function() base[1][2].SizePolicy = "Stretch" end)
  pcall(function() base.AutoClose = false; base.AlignmentH = "Center"; base.AlignmentV = "Center" end)
  add(base, "TitleBar", function(tb)
    tb.Anchors = "0,0"
    pcall(function() tb.Columns = 2; tb.Rows = 1 end)
    pcall(function() tb[2][2].SizePolicy = "Fixed"; tb[2][2].Size = "50" end)
    local t = tb:Append("TitleButton")
    pcall(function() t.Anchors = "0,0" end)
    t.Text = "LumiNode Monitor"
    local x = tb:Append("CloseButton")
    pcall(function() x.Anchors = "1,0" end)
  end)
  local frame = add(base, "DialogFrame", function(f)
    pcall(function() f.Anchors = "0,1"; f.W = "100%"; f.H = "100%" end)
  end)
  local host = frame or base

  dash.left = add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = 0, 0, RX - 10, INNER_H
    pcall(function() o.BackColor = C_TRANS; o.Interactive = false end)
  end)
  local half = math.floor((LEFT_W - 4) / 2)
  button(host, 12, SB_ADD_Y, half, BTN_H, "", { kind = "remove" })
  add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = 12 + math.floor((half - 28) / 2), SB_ADD_Y + 6, 28, 28
    pcall(function() o.BackColor = C_ERR; o.Texture = "minus"; o.Interactive = false end)
  end)
  button(host, 12 + half + 4, SB_ADD_Y, half, BTN_H, "", { kind = "add" })
  add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = 12 + half + 4 + math.floor((half - 28) / 2), SB_ADD_Y + 6, 28, 28
    pcall(function() o.BackColor = C_ON; o.Texture = "plus"; o.Interactive = false end)
  end)
  label(host, 12, SB_DISC_Y, LEFT_W, BTN_H, "", nil, C_OFF)
  dash.scan_fill = label(host, 12, SB_DISC_Y, 0, BTN_H, "", nil, C_ON)
  dash.scan_btn = button(host, 12, SB_DISC_Y, LEFT_W, BTN_H, scan_text(), { kind = "scan" }, C_TRANS)
  dash.right = add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = 0, 0, WIN_W, INNER_H
    pcall(function() o.BackColor = C_TRANS; o.Interactive = false end)
  end)
  build_left()
  build_right()
  update_scan_button()
  pcall(function() base:WaitInit() end)
  return true
end

signalTable.OnAction = function(caller)
  local a = dash.act_of[tostring(caller)]
  if a then app.actions[#app.actions + 1] = a end
end

-- ============================================================
-- ACTIONS
-- ============================================================
local function popup(display, title, items)
  local ok, idx, val = pcall(PopupInput, { title = title, caller = display, items = items })
  if not ok then L("PopupInput failed: %s", tostring(idx)); return nil end
  if type(val) == "string" and val ~= "" then return val end
  if type(idx) == "number" then return items[idx] end
  return nil
end

local function confirm(title, msg)
  if type(Confirm) == "function" then return Confirm(title, msg) end
  return true
end

local function select_device()
  local d = dash.devices[dash.sel]
  if d then d.t = 100000; d.ios = nil; d.blocks = nil; d.src = {}; d.checked = nil; d.q = {} end
end

local function do_action(display, a)
  local k = a.kind
  if k == "select" then
    dash.sel = a.i
    build_left(); build_right(); return
  elseif k == "page" then
    dash.page = dash.page + a.d; build_left(); return
  elseif k == "scan" then
    if app.scan then scan_cancel() else scan_start() end
    update_scan_button(); return
  elseif k == "add" then
    local res = TextInput("Add LumiNode by IP address", DEFAULT_PREFIX)
    local ip = norm_ip(res)
    if not ip then if res and res ~= "" then app.warn = { title = "Add", msg = "Not a valid IP: " .. res } end; return end
    for i, d in ipairs(dash.devices) do if d.ip == ip then dash.sel = i; build_left(); build_right(); return end end
    dash.devices[#dash.devices + 1] = new_device(ip)
    dash.sel = #dash.devices
    save_devices(dash.devices)
    build_left(); build_right(); return
  elseif k == "remove" then
    local d = dash.devices[dash.sel]
    if not d then return end
    if not confirm("Remove node", "Remove " .. d.name .. " (" .. d.ip .. ") from this list?\nThe node itself is not changed.") then return end
    for _, r in ipairs(d.reqs) do http_close(r) end
    table.remove(dash.devices, dash.sel)
    dash.sel = math.min(dash.sel, #dash.devices)
    save_devices(dash.devices)
    build_left(); build_right(); return
  end

  local dev = dash.devices[dash.sel]
  if not dev then return end
  if k == "refresh" then
    select_device(); return
  elseif k == "rename" then
    local res = TextInput("List name for " .. dev.ip, dev.name)
    if res and res ~= "" then dev.name = res; save_devices(dash.devices); build_left(); dash.dirty = true end
    return
  elseif k == "ip" then
    local res = TextInput("Node IP (list only - set the node's own IP on the node)", dev.ip)
    local ip = norm_ip(res)
    if ip and ip ~= dev.ip then
      for _, r in ipairs(dev.reqs) do http_close(r) end
      local name = dev.name
      dash.devices[dash.sel] = new_device(ip, name)
      save_devices(dash.devices); build_left(); build_right()
    end
    return
  end

  if not dev.online or not dev.blocks then
    app.warn = { title = "Offline", msg = dev.name .. " is not answering." }
    return
  end

  if k == "signal" then
    if #dev.q == 0 then check_signal(dev) end
    return
  end

  if k == "identify" then
    enqueue(dev, "GET", "/api/identify", nil, nil)
    return
  end

  local ports = port_list(dev)

  if k == "fill" then
    -- one write per network input, ports 1..n in order; shared inputs only once
    local targets, seen = {}, {}
    for _, p in ipairs(ports) do
      local inp = p.inputs[1] and io_by_id(dev, p.inputs[1].id)
      if is_network(inp) and not seen[inp.id] then seen[inp.id] = true; targets[#targets + 1] = inp end
    end
    if #targets == 0 then app.warn = { title = "Fill", msg = "No sACN / Art-Net fed ports to fill." }; return end
    local res = TextInput("Start universe for " .. #targets .. " port(s), consecutive", tostring(targets[1].universe or 1))
    local start = tonumber(res)
    if not start then return end
    start = math.floor(start)
    local list = {}
    for n, inp in ipairs(targets) do
      local u = start + n - 1
      local lo, hi = universe_limits(inp.io_class)
      if u < lo or u > hi then
        app.warn = { title = "Fill", msg = string.format("Universe %d is out of range (%d-%d).", u, lo, hi) }
        return
      end
      if u ~= inp.universe then
        list[#list + 1] = { io = inp, body = copy_io(inp, { universe = u }), want = { universe = u } }
      end
    end
    if #list == 0 then return end
    if not confirm("Fill Universes", string.format("Change %d input(s) on %s to universes %d-%d?",
                   #list, dev.name, start, start + #targets - 1)) then return end
    write_many(dev, list)
    return
  end

  local p = ports[a.idx]
  if not p then return end
  if k == "label" then
    local res = TextInput(string.format("%s  Port %d  label", dev.name, a.idx), tostring(p.io.name or ""))
    if not res or res == "" or res == p.io.name then return end
    write_io(dev, p.io, copy_io(p.io, { name = res }), { name = res })
    return
  end

  local inp = p.inputs[1] and io_by_id(dev, p.inputs[1].id)
  if not is_network(inp) then return end
  local shared = ports_using(dev, inp.id)
  local note = #shared > 1 and ("  (shared by ports " .. table.concat(shared, ", ") .. ")") or ""
  if k == "univ" then
    local lo, hi = universe_limits(inp.io_class)
    local res = TextInput(string.format("%s  Port %d  %s universe (%d-%d)%s", dev.name, a.idx,
                          proto_name(inp), lo, hi, note), tostring(inp.universe))
    local u = tonumber(res)
    if not u then return end
    u = math.floor(u)
    if u < lo or u > hi then
      app.warn = { title = "Universe", msg = string.format("%d is out of range (%d-%d).", u, lo, hi) }
      return
    end
    if u ~= inp.universe then write_io(dev, inp, copy_io(inp, { universe = u }), { universe = u }) end
  elseif k == "proto" then
    local v = popup(display, string.format("%s  Port %d  protocol%s", dev.name, a.idx, note), { "sACN", "Art-Net" })
    local class = (v == "sACN") and "sacn" or (v == "Art-Net") and "artnet" or nil
    if class == nil or class == inp.io_class then return end
    local lo, hi = universe_limits(class)
    local u = math.max(lo, math.min(hi, inp.universe or lo))
    write_io(dev, inp, protocol_body(inp, class, u), { io_class = class, universe = u })
  end
end

local function show_warn(w)
  L("%s: %s", w.title, w.msg)
  pcall(function()
    MessageBox({ title = w.title, message = w.msg, commands = { { value = 1, name = "OK" } }, timeout = 4000 })
  end)
end

-- ============================================================
-- MAIN
-- ============================================================
local function close_all()
  if app.scan then scan_close(app.scan); app.scan = nil end
  for _, d in ipairs(dash.devices) do
    for _, r in ipairs(d.reqs) do http_close(r) end
    d.reqs, d.q = {}, {}
  end
end

local function Main(display_handle)
  L("start")
  if not socket_lib then L("WARNING: require('socket') failed - networking disabled") end
  setup_colors()
  local display = display_handle or (GetFocusDisplay and GetFocusDisplay())
  if not display then L("no display"); return end

  dash.devices = load_devices()
  dash.sel = (#dash.devices > 0) and 1 or 0
  dash.page = 0
  app.done, app.actions, app.scan, app.warn = false, {}, nil, nil
  if not build(display) then return end
  if #dash.devices == 0 then scan_start(); update_scan_button() end

  while not app.done do
    coroutine.yield(YIELD_S)
    if not base_alive() then L("window closed"); break end

    if app.warn then local w = app.warn; app.warn = nil; show_warn(w) end
    if #app.actions > 0 then
      local a = table.remove(app.actions, 1)
      local ok, e = pcall(do_action, display, a)
      if not ok then L("action %s failed: %s", tostring(a.kind), tostring(e)) end
    end

    if app.scan then scan_tick() end
    for i, d in ipairs(dash.devices) do dev_tick(d, i == dash.sel) end

    if dash.list_dirty then build_left() end
    if dash.dirty then refresh_right() end
    if dash.scan_dirty then update_scan_button() end
  end
  close_all()
  pcall(function() CloseAllOverlays() end)
  L("end")
end

local function Cleanup()
  close_all()
  if type(CloseAllOverlays) == "function" then pcall(CloseAllOverlays) end
end

return Main, Cleanup
