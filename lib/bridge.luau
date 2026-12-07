--!strict
-- The screen bridge (`native/`, Rust binary `sims-bridge`): finding or building the binary,
-- running it as one long-lived child, and keeping its set of attached devices in step with
-- the devices that are running. The bridge serves each device's screen page on
-- http://127.0.0.1:<port>/<token>/screen/<id>; `M.url` builds those addresses.
--
-- Binaries, in order of preference (same scheme as office预览's renderer):
--   1. `<data>/bin/sims-bridge` built by scripts/build.sh, when its `.version` is the expected one;
--   2. the package's prebuilt `bin/macos/sims-bridge` / `bin/linux/sims-bridge-<arch>` with
--      `bin/VERSION`;
--   3. none: build from `native/` (needs cargo).
-- Port and token are kept in tern.kv, so a reload brings the bridge back on the same address
-- and open screen pages reconnect by themselves.

local types = require("./types")
local util = require("./util")

local M = {}

export type Status = "off" | "building" | "starting" | "ready" | "error"

-- What the bridge last said about a device's stream.
export type Screen = {
	state: string,
	w: number?,
	h: number?,
	viewers: number,
	error: string?,
}

local BUILD_TIMEOUT_MS = 20 * 60 * 1000
local KV_KEY = "bridge"
local MAX_RESTARTS = 3

type Waiter = (ok: boolean, err: string?) -> ()

export type Tools = { adb: string?, axe: string? }

local st = {
	status = "off" :: Status,
	error = nil :: string?,
	port = nil :: number?,
	token = nil :: string?,
	version = nil :: string?,
	child = nil :: Child?,
	-- Device id → the attach line last sent (re-sent only when it changes).
	attached = {} :: { [string]: string },
	screens = {} :: { [string]: Screen },
	-- Called after anything here changed (status, screens, a screenshot).
	notify = nil :: ((ev: { [string]: any }?) -> ())?,
	restarts = 0,
	-- Devices to attach once the bridge is ready.
	want = {} :: { types.Device },
	building = nil :: { Waiter }?,
	shot_dir = nil :: string?,
	-- Tool paths passed to `serve` (adb for Android paste, axe for iOS); nil lets the bridge look.
	tools = {} :: Tools,
}

local function changed(ev: { [string]: any }?)
	local fn = st.notify
	if fn then
		fn(ev)
	end
end

local function read_trim(path: string): string?
	local text = util.read(path)
	return if text then util.trim(text) else nil
end

-- The crate version the sources declare (native/Cargo.toml), else bin/VERSION.
local function expected_version(): string?
	local text = util.read(tern.plugin.dir .. "/native/Cargo.toml")
	if text then
		local v = string.match(text, '%[package%][^%[]-\nversion%s*=%s*"([^"]+)"')
		if v then
			return v
		end
	end
	return read_trim(tern.plugin.dir .. "/bin/VERSION")
end

local function linux_arch(): string?
	local head = util.read("/bin/sh", 64)
	if head and string.sub(head, 1, 4) == "\127ELF" then
		local lo, hi = string.byte(head, 19, 20)
		local machine = (lo or 0) + (hi or 0) * 256
		return if machine == 0x3E then "x86_64" elseif machine == 0xB7 then "aarch64" else nil
	end
	return nil
end

-- The package's prebuilt binary for this machine, when it ships one of the expected version.
function M.packaged(): string?
	local rel: string? = nil
	if tern.runtime.os == "macos" then
		rel = "bin/macos/sims-bridge"
	elseif tern.runtime.os == "linux" then
		local arch = linux_arch()
		rel = if arch then "bin/linux/sims-bridge-" .. arch else nil
	end
	if rel == nil then
		return nil
	end
	local path = tern.plugin.dir .. "/" .. rel
	if not util.exists(path) then
		return nil
	end
	local want = expected_version()
	if want ~= nil and read_trim(tern.plugin.dir .. "/bin/VERSION") ~= want then
		return nil
	end
	return path
end

function M.installed(): string
	return tern.plugin.data .. "/bin/sims-bridge"
end

local function installed_ok(): boolean
	local bin = M.installed()
	if not util.exists(bin) then
		return false
	end
	local want = expected_version()
	return want == nil or read_trim(bin .. ".version") == want
end

-- The binary to run, nil when none is usable yet.
function M.binary(): string?
	if installed_ok() then
		return M.installed()
	end
	return M.packaged()
end

function M.can_build(): boolean
	return tern.runtime.os ~= "windows" and util.exists(tern.plugin.dir .. "/native/Cargo.toml")
end

-- Builds and installs the binary (scripts/build.sh); concurrent callers share one build.
function M.build(done: Waiter)
	local pending = st.building
	if pending then
		table.insert(pending, done)
		return
	end
	local list: { Waiter } = { done }
	st.building = list
	local function finish(ok: boolean, err: string?)
		st.building = nil
		for _, w in list do
			w(ok, err)
		end
	end
	util.run(
		{ "/bin/sh", tern.plugin.dir .. "/scripts/build.sh", tern.plugin.data },
		{ timeout_ms = BUILD_TIMEOUT_MS },
		function(r)
			if r.status == 0 and installed_ok() then
				finish(true, nil)
			else
				finish(false, util.failure(r, "构建画面组件"))
			end
		end
	)
end

function M.building(): boolean
	return st.building ~= nil
end

-- 32 hex digits: not a secret worth more than keeping other local pages off the bridge.
local function new_token(): string
	local seed = table.concat({
		tostring(tern.now()),
		tostring(os.time()),
		tostring(os.clock()),
		tostring(math.random()),
		tostring(math.random()),
		tern.plugin.data,
	}, "|")
	return string.sub(tern.sha256(seed), 1, 32)
end

local function saved(): { port: number?, token: string? }
	local ok, v = pcall(tern.kv.get, KV_KEY)
	if ok and type(v) == "table" then
		return {
			port = if type(v.port) == "number" then v.port else nil,
			token = if type(v.token) == "string" and #v.token == 32 then v.token else nil,
		}
	end
	return {}
end

local function remember(port: number, token: string)
	pcall(tern.kv.set, KV_KEY, { port = port, token = token })
end

local function send(msg: { [string]: any }): boolean
	local child = st.child
	if child == nil or st.status ~= "ready" then
		return false
	end
	local ok = pcall(function()
		child:write(tern.json.encode(msg) .. "\n")
	end)
	return ok
end

local function attach_msg(d: types.Device): { [string]: any }?
	if d.platform == "android" then
		local g = d.grpc
		if g == nil or d.serial == nil then
			return nil
		end
		return {
			op = "attach",
			id = d.id,
			platform = "android",
			name = d.name,
			serial = d.serial,
			grpc_port = g.port,
			grpc_token = g.token,
		}
	end
	if d.udid == nil then
		return nil
	end
	return { op = "attach", id = d.id, platform = "ios", name = d.name, udid = d.udid }
end

-- Attaches every running device in `devices` and detaches the others. Cheap to call often:
-- only changes go to the bridge.
function M.sync(devices: { types.Device })
	st.want = devices
	if st.status ~= "ready" then
		return
	end
	local live: { [string]: boolean } = {}
	for _, d in devices do
		if d.state == "on" then
			local msg = attach_msg(d)
			if msg then
				live[d.id] = true
				local line = tern.json.encode(msg)
				if st.attached[d.id] ~= line and send(msg) then
					st.attached[d.id] = line
				end
			end
		end
	end
	for id in st.attached do
		if not live[id] then
			send({ op = "detach", id = id })
			st.attached[id] = nil
			st.screens[id] = nil
		end
	end
end

local function on_line(line: string)
	local ev = util.json_decode(line)
	if type(ev) ~= "table" then
		return
	end
	if ev.ev == "ready" and type(ev.port) == "number" then
		st.status = "ready"
		st.error = nil
		st.port = ev.port
		st.version = if type(ev.version) == "string" then ev.version else nil
		st.restarts = 0
		if st.token then
			remember(ev.port, st.token)
		end
		st.attached = {}
		if st.shot_dir then
			send({ op = "shot_dir", path = st.shot_dir })
		end
		M.sync(st.want)
		changed(nil)
	elseif ev.ev == "screen" and type(ev.id) == "string" then
		st.screens[ev.id] = {
			state = if type(ev.state) == "string" then ev.state else "idle",
			w = if type(ev.w) == "number" then ev.w else nil,
			h = if type(ev.h) == "number" then ev.h else nil,
			viewers = if type(ev.viewers) == "number" then ev.viewers else 0,
			error = if type(ev.error) == "string" then ev.error else nil,
		}
		changed(nil)
	elseif ev.ev == "screenshot" or ev.ev == "shutdown" then
		changed(ev)
	elseif ev.ev == "log" and type(ev.msg) == "string" then
		if ev.level == "error" then
			tern.log.error("sims-bridge:", ev.msg)
		elseif ev.level == "warn" then
			tern.log.warn("sims-bridge:", ev.msg)
		else
			tern.log.info("sims-bridge:", ev.msg)
		end
	end
end

local spawn_bridge: (bin: string) -> ()

local function exited(child: Child, status: number, stderr: string)
	if st.child ~= child then
		return
	end
	st.child = nil
	st.attached = {}
	st.screens = {}
	if st.status == "off" then
		return
	end
	st.restarts += 1
	local msg = util.tail(stderr, 4)
	st.error = if msg ~= "" then msg else "画面组件已退出（" .. tostring(status) .. "）"
	if st.restarts <= MAX_RESTARTS then
		st.status = "starting"
		changed(nil)
		tern.timer(800 * st.restarts, function()
			local bin = M.binary()
			if st.status == "starting" and st.child == nil and bin then
				spawn_bridge(bin)
			end
		end)
	else
		st.status = "error"
		changed(nil)
	end
end

spawn_bridge = function(bin: string)
	local prev = saved()
	local token = st.token or prev.token or new_token()
	st.token = token
	local argv = { bin, "serve", "--port", tostring(st.port or prev.port or 0), "--token", token }
	if st.tools.adb then
		table.insert(argv, "--adb")
		table.insert(argv, st.tools.adb)
	end
	if st.tools.axe then
		table.insert(argv, "--axe")
		table.insert(argv, st.tools.axe)
	end
	local errs: { string } = {}
	local child: Child? = nil
	local ok, err = pcall(function()
		child = tern.process.spawn(argv, {
			env = util.env(),
			stdout = function(line: string)
				on_line(line)
			end,
			stderr = function(line: string)
				table.insert(errs, line)
				if #errs > 20 then
					table.remove(errs, 1)
				end
			end,
			exit = function(r: SpawnExit)
				local c = child
				if c then
					exited(c, r.status, table.concat(errs, "\n"))
				end
			end,
		})
	end)
	if not ok or child == nil then
		st.status = "error"
		st.error = "无法启动画面组件：" .. tostring(err)
		changed(nil)
		return
	end
	st.child = child
end

-- Starts the bridge (building it first when needed). Idempotent; `notify` replaces the
-- change callback and `tools` the tool paths the next start passes on.
function M.start(notify: ((ev: { [string]: any }?) -> ())?, tools: Tools?)
	if notify then
		st.notify = notify
	end
	if tools then
		st.tools = tools
	end
	if st.status == "ready" or st.status == "starting" or st.status == "building" then
		return
	end
	local bin = M.binary()
	if bin then
		st.status = "starting"
		st.error = nil
		st.restarts = 0
		changed(nil)
		spawn_bridge(bin)
		return
	end
	if not M.can_build() then
		st.status = "error"
		st.error = "这个插件包没有附带画面组件，也无法从源码构建"
		changed(nil)
		return
	end
	st.status = "building"
	st.error = nil
	changed(nil)
	M.build(function(ok, err)
		if (st.status :: Status) ~= "building" then
			return
		end
		local built = M.binary()
		if ok and built then
			st.status = "starting"
			changed(nil)
			spawn_bridge(built)
		else
			st.status = "error"
			st.error = err or "构建画面组件失败"
			changed(nil)
		end
	end)
end

-- Retries after an error (a new build when the binary is missing).
function M.retry()
	if st.status == "error" then
		st.status = "off"
		st.restarts = 0
	end
	M.start(nil)
end

-- Stops the bridge (plugin unload).
function M.stop()
	st.status = "off"
	local child = st.child
	st.child = nil
	st.attached = {}
	st.screens = {}
	if child then
		pcall(function()
			child:close_stdin()
		end)
		pcall(function()
			child:kill("terminate")
		end)
	end
end

function M.status(): Status
	return st.status
end

function M.error(): string?
	return st.error
end

function M.screen(id: string): Screen?
	return st.screens[id]
end

-- Whether the bridge serves this device now.
function M.attached(id: string): boolean
	return st.attached[id] ~= nil
end

-- Screen pages open now, over every device.
function M.viewers(): number
	local n = 0
	for _, s in st.screens do
		n += s.viewers
	end
	return n
end

-- The device's screen page, nil until the bridge is ready and the device attached.
function M.url(id: string, embed: boolean?): string?
	if st.status ~= "ready" or st.port == nil or st.token == nil or st.attached[id] == nil then
		return nil
	end
	local url = "http://127.0.0.1:" .. tostring(st.port) .. "/" .. st.token .. "/screen/" .. util.url_encode(id)
	return if embed then url .. "?embed=1" else url
end

-- The address prefix every screen page starts with (for the window half's link route).
function M.base(): string?
	if st.status ~= "ready" or st.port == nil or st.token == nil then
		return nil
	end
	return "http://127.0.0.1:" .. tostring(st.port) .. "/" .. st.token .. "/"
end

function M.set_shot_dir(path: string)
	st.shot_dir = path
	send({ op = "shot_dir", path = path })
end

return M
