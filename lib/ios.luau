--!strict
-- iOS simulators through Xcode's `simctl`: what is installed, the simulators with their runtimes and
-- device types, the lifecycle (boot, shut down, erase, clone, delete, rename), the small conveniences
-- (screenshot, appearance, status bar, install, open URL), runtime download and AXe install.
-- Every function that runs a process is async and reports failure as a short Chinese message.

local util = require("./util")
local types = require("./types")

local M = {}

function M.supported(): boolean
	return tern.runtime.os == "macos"
end

-- ---------------------------------------------------------------- helpers

-- `what` and the tool's own explanation, minus simctl's "An error was encountered ..." boilerplate.
local function problem(r: util.Result, what: string): string
	if r.timed_out then
		return what .. "超时"
	end
	local function useful(text: string): string
		local keep: { string } = {}
		for line in string.gmatch(util.tail(text, 6), "[^\n]+") do
			if not util.starts(line, "An error was encountered") then
				table.insert(keep, line)
			end
		end
		while #keep > 3 do
			table.remove(keep, 1)
		end
		return table.concat(keep, "\n")
	end
	local detail = useful(r.stderr)
	if detail == "" then
		detail = useful(r.stdout)
	end
	if detail == "" then
		return what .. "失败（退出码 " .. tostring(r.status) .. "）"
	end
	return what .. "失败：" .. detail
end

-- Whether simctl said the device was already in one of `states` ("current state: Booted").
local function in_state(r: util.Result, states: { string }): boolean
	for _, s in states do
		if string.find(r.stderr, "current state: " .. s, 1, true) then
			return true
		end
	end
	return false
end

local function simctl(args: { string }, timeout_ms: number, cb: (r: util.Result) -> ())
	local argv = { "xcrun", "simctl" }
	for _, a in args do
		table.insert(argv, a)
	end
	util.run(argv, { timeout_ms = timeout_ms }, cb)
end

local function simple(args: { string }, what: string, timeout_ms: number, cb: (err: string?) -> ())
	simctl(args, timeout_ms, function(r)
		cb(if r.status == 0 then nil else problem(r, what))
	end)
end

-- Days since 1970-01-01 of a proleptic Gregorian date.
local function days_from_civil(y: number, m: number, d: number): number
	if m <= 2 then
		y -= 1
	end
	local era = y // 400
	local yoe = y - era * 400
	local mp = (m + 9) % 12
	local doy = (153 * mp + 2) // 5 + d - 1
	local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
	return era * 146097 + doe - 719468
end

-- "2026-12-05T07:37:23Z" (also with fraction and +08:00 offsets) as Unix seconds; nil when it isn't
-- a date after 1970 (simctl writes 0001-01-01 for "never").
local function parse_iso(s: any): number?
	if type(s) ~= "string" then
		return nil
	end
	local y, mo, d, h, mi, sec, rest = string.match(s, "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)(.*)$")
	if y == nil or mo == nil or d == nil or h == nil or mi == nil or sec == nil then
		return nil
	end
	local year = tonumber(y) :: number
	if year < 1970 then
		return nil
	end
	local t = days_from_civil(year, tonumber(mo) :: number, tonumber(d) :: number) * 86400
		+ (tonumber(h) :: number) * 3600
		+ (tonumber(mi) :: number) * 60
		+ (tonumber(sec) :: number)
	local sign, oh, om = string.match(rest or "", "([+-])(%d%d):?(%d%d)$")
	if sign and oh and om then
		local off = (tonumber(oh) :: number) * 3600 + (tonumber(om) :: number) * 60
		t = if sign == "+" then t - off else t + off
	end
	return t
end

-- "iPhone"/"Apple Watch"/... (productFamily) → iphone | ipad | watch | tv | vision.
local function type_family(product: any): string
	local p = string.lower(tostring(product or ""))
	p = string.gsub(p, "^apple%s+", "")
	if p == "vision pro" then
		return "vision"
	end
	return p
end

-- Device.family from DeviceType.family.
local function device_family(family: string): string
	if family == "iphone" then
		return "phone"
	elseif family == "ipad" then
		return "tablet"
	end
	return family
end

-- "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4" → "iOS 27.2".
local function runtime_name(id: string): string
	local tail = string.gsub(id, "^com%.apple%.CoreSimulator%.SimRuntime%.", "")
	local platform, rest = string.match(tail, "^(%a+)%-(.+)$")
	if platform == nil or rest == nil then
		return tail
	end
	local nums: { string } = {}
	for part in string.gmatch(rest, "[^%-]+") do
		if not string.match(part, "^%d+$") then
			break
		end
		table.insert(nums, part)
	end
	if #nums == 0 then
		return platform
	end
	return platform .. " " .. table.concat(nums, ".")
end

-- "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro" → "iPhone 18 Pro" (a type missing from the list).
local function type_label(id: string): string
	local tail = string.gsub(id, "^com%.apple%.CoreSimulator%.SimDeviceType%.", "")
	return (string.gsub(tail, "%-", " "))
end

local function str(v: any): string?
	return if type(v) == "string" and v ~= "" then v else nil
end

local function num(v: any): number?
	return if type(v) == "number" then v else nil
end

local STATES: { [string]: types.DeviceState } = {
	Booted = "on",
	Booting = "booting",
	["Shutting Down"] = "stopping",
}

-- ---------------------------------------------------------------- environment

-- The app that shows simulators: DeviceHub (Xcode 27+, inside Xcode.app/Contents/Applications), else
-- Simulator.app under the developer dir.
local function find_viewer(developer: string): string?
	local hub = util.join(util.dirname(developer), "Applications/DeviceHub.app")
	if util.exists(hub) then
		return hub
	end
	local sim = util.join(developer, "Applications/Simulator.app")
	if util.exists(sim) then
		return sim
	end
	return nil
end

function M.detect(cb: (x: types.Xcode) -> ())
	local x: types.Xcode = { simctl = false }
	if not M.supported() then
		cb(x)
		return
	end
	x.brew = util.which("brew")
	-- xcode-select answers at once and says whether Xcode tools exist at all; `xcodebuild` and `xcrun`
	-- shims would pop up an install dialog without them, so those two wait for it. AXe runs alongside.
	local pending = 2
	local function step()
		pending -= 1
		if pending == 0 then
			cb(x)
		end
	end

	util.run({ "xcode-select", "-p" }, { timeout_ms = 10000 }, function(r)
		local developer = if r.status == 0 then util.trim(r.stdout) else ""
		if developer ~= "" then
			x.developer = developer
			x.viewer = find_viewer(developer)
			pending += 2
			util.run({ "xcodebuild", "-version" }, { timeout_ms = 30000 }, function(v)
				if v.status == 0 then
					x.version = string.match(v.stdout, "^%s*(Xcode[^\r\n]*)")
					x.build = string.match(v.stdout, "Build version%s+(%S+)")
				end
				step()
			end)
			util.run({ "xcrun", "simctl", "help" }, { timeout_ms = 30000 }, function(h)
				x.simctl = h.status == 0
				step()
			end)
		end
		step()
	end)

	local axe = util.which("axe")
	if axe then
		x.axe = axe
		util.run({ axe, "--version" }, { timeout_ms = 10000 }, function(v)
			if v.status == 0 then
				local ver = util.trim(v.stdout)
				ver = string.gsub(ver, "^[Vv]", "")
				x.axe_version = if ver ~= "" then ver else nil
			end
			step()
		end)
	else
		step()
	end
end

-- ---------------------------------------------------------------- listing

function M.list(cb: (devices: { types.Device }?, runtimes: { types.Runtime }?, dtypes: { types.DeviceType }?, err: string?) -> ())
	simctl({ "list", "-j" }, 30000, function(r)
		if r.status ~= 0 then
			cb(nil, nil, nil, problem(r, "读取模拟器列表"))
			return
		end
		local data: any = util.json_decode(r.stdout)
		if type(data) ~= "table" then
			cb(nil, nil, nil, "无法解析模拟器列表")
			return
		end

		local dtypes: { types.DeviceType } = {}
		local type_by_id: { [string]: types.DeviceType } = {}
		for _, t in (data.devicetypes or {}) :: { any } do
			local id, name = str(t.identifier), str(t.name)
			if id and name then
				local dt: types.DeviceType = {
					id = id,
					name = name,
					family = type_family(t.productFamily),
					model = str(t.modelIdentifier),
				}
				table.insert(dtypes, dt)
				type_by_id[id] = dt
			end
		end

		local runtimes: { types.Runtime } = {}
		local runtime_by_id: { [string]: types.Runtime } = {}
		for _, t in (data.runtimes or {}) :: { any } do
			local id = str(t.identifier)
			if id then
				local supported: { string } = {}
				for _, s in (t.supportedDeviceTypes or {}) :: { any } do
					local sid = str(s.identifier)
					if sid then
						table.insert(supported, sid)
					end
				end
				local rt: types.Runtime = {
					id = id,
					name = str(t.name) or runtime_name(id),
					platform = str(t.platform) or (string.match(runtime_name(id), "^%S+") or ""),
					version = str(t.version) or "",
					build = str(t.buildversion),
					available = t.isAvailable ~= false,
					error = str(t.availabilityError),
					types = supported,
				}
				table.insert(runtimes, rt)
				runtime_by_id[id] = rt
			end
		end

		local devices: { types.Device } = {}
		local keys: { string } = {}
		for key in (data.devices or {}) :: { [string]: any } do
			table.insert(keys, key)
		end
		table.sort(keys)
		for _, key in keys do
			local rt = runtime_by_id[key]
			local os_name = if rt then rt.name else runtime_name(key)
			for _, d in data.devices[key] :: { any } do
				local udid = str(d.udid)
				if udid then
					local type_id = str(d.deviceTypeIdentifier)
					local dt = if type_id then type_by_id[type_id] else nil
					local family = if dt then dt.family else type_family(string.match(type_id or "", "SimDeviceType%.(%a+)"))
					table.insert(devices, {
						id = "ios:" .. udid,
						platform = "ios",
						name = str(d.name) or udid,
						state = STATES[d.state] or "off",
						os = os_name,
						model = if dt then dt.name elseif type_id then type_label(type_id) else "",
						family = device_family(family),
						screen = nil,
						size = num(d.dataPathSize),
						path = str(d.dataPath),
						udid = udid,
						runtime = key,
						available = d.isAvailable ~= false,
						error = str(d.availabilityError),
						last_used = parse_iso(d.lastBootedAt) or parse_iso(d.lastUsedAt),
					} :: types.Device)
				end
			end
		end
		cb(devices, runtimes, dtypes, nil)
	end)
end

-- "iPhone 18 Pro", or "iPhone 18 Pro (2)" (then 3, ...) when that name is taken.
function M.default_name(type_name: string, existing: { string }): string
	local taken: { [string]: boolean } = {}
	for _, n in existing do
		taken[n] = true
	end
	if not taken[type_name] then
		return type_name
	end
	local n = 2
	while taken[type_name .. " (" .. tostring(n) .. ")"] do
		n += 1
	end
	return type_name .. " (" .. tostring(n) .. ")"
end

-- ---------------------------------------------------------------- lifecycle

function M.boot(udid: string, cb: (err: string?) -> ())
	simctl({ "boot", udid }, 120000, function(r)
		if r.status == 0 or in_state(r, { "Booted", "Booting" }) then
			cb(nil)
		else
			cb(problem(r, "启动模拟器"))
		end
	end)
end

function M.shutdown(udid: string, cb: (err: string?) -> ())
	simctl({ "shutdown", udid }, 60000, function(r)
		if r.status == 0 or in_state(r, { "Shutdown", "Shutting Down" }) then
			cb(nil)
		else
			cb(problem(r, "关闭模拟器"))
		end
	end)
end

function M.erase(udid: string, cb: (err: string?) -> ())
	simple({ "erase", udid }, "抹掉模拟器", 120000, cb)
end

function M.delete(udid: string, cb: (err: string?) -> ())
	simple({ "delete", udid }, "删除模拟器", 120000, cb)
end

function M.rename(udid: string, name: string, cb: (err: string?) -> ())
	if util.trim(name) == "" then
		cb("名称不能为空")
		return
	end
	simple({ "rename", udid, name }, "重命名模拟器", 30000, cb)
end

-- The UDID simctl printed (create/clone write only it on stdout).
local function printed_udid(r: util.Result): string?
	for _, line in util.lines(r.stdout) do
		local t = util.trim(line)
		if string.match(t, "^%x+%-%x+%-%x+%-%x+%-%x+$") then
			return t
		end
	end
	return nil
end

local function with_udid(args: { string }, what: string, timeout_ms: number, cb: (udid: string?, err: string?) -> ())
	simctl(args, timeout_ms, function(r)
		if r.status ~= 0 then
			cb(nil, problem(r, what))
			return
		end
		local udid = printed_udid(r)
		if udid == nil then
			cb(nil, what .. "失败：未返回设备 ID")
			return
		end
		cb(udid, nil)
	end)
end

function M.clone(udid: string, name: string, cb: (udid: string?, err: string?) -> ())
	if util.trim(name) == "" then
		cb(nil, "名称不能为空")
		return
	end
	with_udid({ "clone", udid, name }, "复制模拟器", 600000, cb)
end

function M.create(name: string, type_id: string, runtime_id: string, cb: (udid: string?, err: string?) -> ())
	if util.trim(name) == "" then
		cb(nil, "名称不能为空")
		return
	end
	with_udid({ "create", name, type_id, runtime_id }, "创建模拟器", 120000, cb)
end

function M.delete_unavailable(cb: (err: string?) -> ())
	simple({ "delete", "unavailable" }, "清理不可用的模拟器", 300000, cb)
end

-- ---------------------------------------------------------------- viewer

-- Opens the viewer app. Simulator.app takes `-CurrentDeviceUDID` to show that device; DeviceHub.app
-- (Xcode 27+) has no such argument, so it just comes to the front.
function M.open_viewer(x: types.Xcode, udid: string?, cb: (err: string?) -> ())
	local viewer = x.viewer
	if viewer == nil then
		cb("未找到 Xcode 的模拟器窗口应用（DeviceHub / Simulator）")
		return
	end
	local argv = { "open", "-a", viewer }
	if udid and util.basename(viewer) == "Simulator.app" then
		table.insert(argv, "--args")
		table.insert(argv, "-CurrentDeviceUDID")
		table.insert(argv, udid)
	end
	util.run(argv, { timeout_ms = 15000 }, function(r)
		cb(if r.status == 0 then nil else problem(r, "打开模拟器窗口"))
	end)
end

-- ---------------------------------------------------------------- device tools

function M.install_app(udid: string, path: string, cb: (err: string?) -> ())
	simple({ "install", udid, path }, "安装应用", 180000, cb)
end

function M.open_url(udid: string, url: string, cb: (err: string?) -> ())
	simple({ "openurl", udid, url }, "打开链接", 30000, cb)
end

function M.screenshot(udid: string, path: string, cb: (err: string?) -> ())
	simple({ "io", udid, "screenshot", "--type=png", path }, "截图", 30000, cb)
end

-- true = dark, false = light; nil with a message when the runtime can't say.
function M.appearance(udid: string, cb: (dark: boolean?, err: string?) -> ())
	simctl({ "ui", udid, "appearance" }, 15000, function(r)
		if r.status ~= 0 then
			cb(nil, problem(r, "读取外观"))
			return
		end
		local v = string.lower(util.trim(r.stdout))
		if v == "dark" then
			cb(true, nil)
		elseif v == "light" then
			cb(false, nil)
		else
			cb(nil, "无法读取外观（" .. (if v == "" then "无输出" else v) .. "）")
		end
	end)
end

function M.set_appearance(udid: string, dark: boolean, cb: (err: string?) -> ())
	simple({ "ui", udid, "appearance", if dark then "dark" else "light" }, "切换外观", 15000, cb)
end

-- clean = true: the tidy 9:41 status bar of Apple's screenshots; false: back to the real one.
function M.status_bar(udid: string, clean: boolean, cb: (err: string?) -> ())
	if not clean then
		simple({ "status_bar", udid, "clear" }, "还原状态栏", 15000, cb)
		return
	end
	simple({
		"status_bar", udid, "override",
		"--time", "9:41",
		"--dataNetwork", "wifi",
		"--wifiMode", "active",
		"--wifiBars", "3",
		"--cellularMode", "active",
		"--cellularBars", "4",
		"--batteryState", "charged",
		"--batteryLevel", "100",
	}, "设置状态栏", 15000, cb)
end

-- ---------------------------------------------------------------- long jobs

-- Runs `argv` as a child whose output (cut at \r and \n: both tools redraw progress in place) feeds
-- `hooks`: a line with a percentage is progress, any other is a log line. Failure reports `what` and
-- the last log lines; cancel kills the child and finishes with "已取消".
local function spawn_job(argv: { string }, env: { [string]: string }?, hooks: types.Hooks, what: string): types.Cancel
	local finished = false
	local last_p: number? = nil
	local recent: { string } = {}

	local function finish(err: string?)
		if not finished then
			finished = true
			hooks.done(err)
		end
	end

	local function piece(text: string)
		local t = util.trim(text)
		if t == "" then
			return
		end
		local p = util.percent(t)
		if p ~= nil then
			if p ~= last_p then
				last_p = p
				if hooks.progress then
					hooks.progress(p, t)
				end
			end
			return
		end
		if hooks.line then
			hooks.line(t)
		end
		table.insert(recent, t)
		if #recent > 4 then
			table.remove(recent, 1)
		end
	end

	-- One buffer per stream: a chunk may end mid-line.
	local function feeder(): ((chunk: string) -> (), () -> ())
		local buf = ""
		local function feed(chunk: string)
			buf ..= chunk
			while true do
				local at = string.find(buf, "[\r\n]")
				if at == nil then
					break
				end
				piece(string.sub(buf, 1, at - 1))
				buf = string.sub(buf, at + 1)
			end
		end
		local function flush()
			piece(buf)
			buf = ""
		end
		return feed, flush
	end
	local feed_out, flush_out = feeder()
	local feed_err, flush_err = feeder()

	local opts: SpawnOptions = {
		env = util.env(env),
		split = "chunks",
		stdout = function(data: string)
			feed_out(data)
		end,
		stderr = function(data: string)
			feed_err(data)
		end,
		exit = function(res: SpawnExit)
			flush_out()
			flush_err()
			if res.status == 0 then
				if hooks.progress and last_p ~= nil then
					hooks.progress(1, nil)
				end
				finish(nil)
			elseif #recent > 0 then
				finish(what .. "失败：" .. table.concat(recent, "\n"))
			else
				finish(what .. "失败（退出码 " .. tostring(res.status) .. "）")
			end
		end,
	}
	local ok, child = pcall(tern.process.spawn, argv, opts)
	if not ok then
		finish(what .. "无法启动：" .. tostring(child))
		return function() end
	end

	return function()
		if finished then
			return
		end
		pcall(function()
			(child :: Child):kill()
		end)
		finish("已取消")
	end
end

-- Downloads a simulator runtime with `xcodebuild -downloadPlatform` (iOS, watchOS, tvOS, visionOS).
function M.download_runtime(platform: string, hooks: types.Hooks): types.Cancel
	if platform == "xrOS" then
		platform = "visionOS"
	end
	return spawn_job({ "xcodebuild", "-downloadPlatform", platform }, nil, hooks, "下载 " .. platform .. " 运行时")
end

-- Installs the AXe CLI (the iOS screen bridge's input and video tool) with Homebrew.
function M.install_axe(brew: string, hooks: types.Hooks): types.Cancel
	return spawn_job({ brew, "install", "cameroncooke/axe/axe" }, { HOMEBREW_NO_ENV_HINTS = "1" }, hooks, "安装 AXe")
end

return M
