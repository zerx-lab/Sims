--!strict
-- The console block end to end against a fake machine: an Android SDK with one AVD, Xcode with
-- one iPhone simulator, and scripted adb/simctl. Covers the device list, starting an AVD until the
-- screen bridge attaches it, the create sheets, the delete confirmation, the other views and the
-- saved state.

local F = require("./fake_tern")
local harness = require("./harness")

local function eq(a: any, b: any, msg: string?)
	if a ~= b then
		error(`{msg or "eq"}: expected {tostring(b)}, got {tostring(a)}`, 2)
	end
end

local function ok(out: string?): any
	return { status = 0, stdout = out or "", stderr = "", timed_out = false }
end

local HOME = "/home/test"
local SDK = "/sdk"
local AVD = "Pixel_8_API_35"
local UDID = "3F58139E-7447-41A7-8591-62C42033EE96"
local RUNNING = HOME .. "/Library/Caches/TemporaryItems/avd/running"

local LIST = [=[{
  "devicetypes": [
    {"productFamily":"iPhone","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","modelIdentifier":"iPhone19,2","name":"iPhone 18 Pro"}
  ],
  "runtimes": [
    {"isAvailable":true,"version":"27.2","buildversion":"24B8117","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2","platform":"iOS","name":"iOS 27.2",
     "supportedDeviceTypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","name":"iPhone 18 Pro","productFamily":"iPhone"}]}
  ],
  "devices": {
    "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
      {"dataPath":"/sim/data","dataPathSize":1662763008,"udid":"3F58139E-7447-41A7-8591-62C42033EE96","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","state":"Shutdown","name":"iPhone 18 Pro"}
    ]
  }
}]=]

type World = { env: any, def: any, cx: any, st: any, booted: boolean }

local function setup(saved: any?): World
	local env = F.new({ env = { HOME = HOME, PATH = "/usr/bin:/bin", ANDROID_HOME = SDK } })
	local w: World = { env = env, def = nil, cx = nil, st = nil, booted = false }
	env.files[SDK .. "/emulator/emulator"] = "#!"
	-- An Apple Silicon emulator build: the host takes arm64 images.
	env.files[SDK .. "/emulator/qemu/darwin-aarch64/qemu-system-aarch64"] = "#!"
	env.files[SDK .. "/platform-tools/adb"] = "#!"
	env.files[SDK .. "/system-images/android-35/google_apis_playstore/arm64-v8a/source.properties"] = table.concat({
		"Pkg.Desc=Google Play ARM 64 v8a System Image",
		"Pkg.Revision=9",
		"AndroidVersion.ApiLevel=35",
		"SystemImage.Abi=arm64-v8a",
		"SystemImage.TagId=google_apis_playstore",
		"SystemImage.TagDisplay=Google Play",
		"",
	}, "\n")
	env.files[HOME .. "/.android/avd/" .. AVD .. ".ini"] =
		"avd.ini.encoding=UTF-8\npath=" .. HOME .. "/.android/avd/" .. AVD .. ".avd\ntarget=android-35\n"
	env.files[HOME .. "/.android/avd/" .. AVD .. ".avd/config.ini"] = table.concat({
		"avd.ini.displayname=Pixel 8 API 35",
		"image.sysdir.1=system-images/android-35/google_apis_playstore/arm64-v8a/",
		"hw.device.name=pixel_8",
		"hw.lcd.width=1080",
		"hw.lcd.height=2400",
		"hw.lcd.density=420",
		"hw.ramSize=2048",
		"disk.dataPartition.size=6442450944",
		"abi.type=arm64-v8a",
		"tag.id=google_apis_playstore",
		"tag.display=Google Play",
		"",
	}, "\n")
	-- An installed screen bridge, so a running device gets one without building.
	env.files["/data/bin/sims-bridge"] = "#!"
	env.process = function(argv: { string }, _o: any): any
		if argv[1] == "xcode-select" then
			return ok("/Applications/Xcode.app/Contents/Developer\n")
		elseif argv[1] == "xcodebuild" then
			return ok("Xcode 27.2\nBuild version 27B52\n")
		elseif argv[1] == "xcrun" and argv[3] == "list" then
			return ok(LIST)
		elseif argv[1] == SDK .. "/platform-tools/adb" and argv[6] == "sys.boot_completed" then
			return ok(if w.booted then "1\n" else "\n")
		end
		return ok("")
	end
	harness.fresh(env)
	w.def = require("../lib/ui").def
	w.cx = env.cx(1)
	w.st = w.def.init(w.cx, {}, saved)
	env.advance(10)
	return w
end

local function view(w: World): any
	local v = w.def.view(w.st, w.cx)
	for _, region in { "main", "dock", "layer" } do
		if v[region] then
			F.check_keys(v[region], region)
		end
	end
	return v
end

local function key(w: World, name: string, extra: { [string]: any }?): any
	local k: { [string]: any } = { name = name, ctrl = false, alt = false, shift = false, meta = false }
	local ex: { [string]: any } = extra or {}
	for kk, vv in ex do
		k[kk] = vv
	end
	return w.def.key(w.st, k, w.cx)
end

local function find(n: any, pred: (any) -> boolean): any
	local hit = nil
	F.walk(n, function(x)
		if hit == nil and pred(x) then
			hit = x
		end
	end)
	return hit
end

local function kind(n: any, k: string): any
	return find(n, function(x)
		return x.k == k
	end)
end

-- Text of every table cell in the tree (F.text reads node props, not cells).
local function cells_text(n: any): string
	local out: { string } = {}
	local function add(v: any)
		if type(v) == "string" then
			table.insert(out, v)
		elseif type(v) == "table" then
			if type(v.t) == "string" then
				table.insert(out, v.t)
			elseif type(v.text) == "string" then
				table.insert(out, v.text)
			elseif type(v.badge) == "table" then
				add(v.badge.text)
			else
				for _, s in v do
					add(s)
				end
			end
		end
	end
	F.walk(n, function(x)
		if x.k == "table" then
			for _, r in x.p.rows do
				for _, c in r.cells do
					add(c)
				end
			end
		end
	end)
	return table.concat(out, " ")
end

local function call_with(env: any, pred: (argv: { string }) -> boolean): { string }?
	for _, c in env.calls do
		if pred(c.argv) then
			return c.argv
		end
	end
	return nil
end

local function has(argv: { string }, s: string): boolean
	return table.find(argv, s) ~= nil
end

-- ---------------------------------------------------------------- the list

do
	local w = setup()
	local v = view(w)
	local tbl = kind(v.main, "table")
	assert(tbl, "device table")
	local ids: { string } = {}
	for _, r in tbl.p.rows do
		table.insert(ids, r.id)
	end
	eq(#ids, 2, "one AVD and one simulator")
	assert(table.find(ids, "android:" .. AVD), "AVD listed")
	assert(table.find(ids, "ios:" .. UDID), "simulator listed")
	eq(tbl.p.selected, ids[1], "first row selected")
	local names: { [string]: string } = {}
	for _, r in tbl.p.rows do
		names[r.id] = r.cells.name.text
	end
	eq(names["android:" .. AVD], "Pixel 8 API 35", "AVD display name shown")
	eq(names["ios:" .. UDID], "iPhone 18 Pro", "simulator name shown")
	-- The selected device's card: its name and the one primary action.
	assert(string.find(F.text(v.main), "Pixel 8 API 35", 1, true) or string.find(F.text(v.main), "iPhone 18 Pro", 1, true), "detail card")
	local primary = find(v.main, function(x)
		return x.k == "button" and x.p and x.p.variant == "primary"
	end)
	assert(primary and primary.p.text == "启动", "start is the primary action")

	-- Filter keys: 2 = Android only, 3 = iOS only.
	key(w, "2")
	eq(#kind(view(w).main, "table").p.rows, 1, "android filter")
	key(w, "3")
	local rows = kind(view(w).main, "table").p.rows
	eq(#rows, 1, "ios filter")
	eq(rows[1].id, "ios:" .. UDID, "ios row")
	key(w, "1")
	eq(#kind(view(w).main, "table").p.rows, 2, "all again")

	-- Down moves the selection, clamped at the end.
	key(w, "down")
	key(w, "down")
	eq(kind(view(w).main, "table").p.selected, ids[2], "selection moves and clamps")
	eq(key(w, "x"), false, "unbound key changes nothing")
end

-- ---------------------------------------------------------------- start → booted → bridge

do
	local w = setup()
	local env = w.env
	w.def.event(w.st, { ev = "select", id = "main.devices.panes.table", item = "android:" .. AVD }, w.cx)
	key(w, "enter")
	env.drain()
	local launch = call_with(env, function(argv)
		return has(argv, "-avd") and has(argv, AVD)
	end)
	assert(launch, "emulator launched")
	assert(has(launch :: { string }, "-qt-hide-window"), "own window hidden by default")
	assert(string.find(F.text(view(w).main), "启动中", 1, true), "shown as booting")

	-- The emulator writes its discovery file, then Android finishes booting.
	env.files[RUNNING .. "/pid_4242.ini"] = "port.serial=5554\nport.adb=5555\navd.name=" .. AVD .. "\ngrpc.port=8554\ngrpc.token=tok\n"
	w.booted = true
	env.advance(5000)
	env.advance(5000)
	local v = view(w)
	assert(string.find(F.text(v.main), "运行中", 1, true), "shown as running")

	-- The bridge started for the running device; once ready it is told to attach it.
	local child = env.spawns[#env.spawns]
	assert(child and child.argv[1] == "/data/bin/sims-bridge" and child.argv[2] == "serve", "bridge spawned")
	local adb_at = table.find(child.argv, "--adb")
	assert(adb_at and child.argv[adb_at + 1] == SDK .. "/platform-tools/adb", "bridge gets adb for Android paste")
	child.out('{"ev":"ready","port":5000,"version":"0.1.0"}')
	env.drain()
	local attach = nil
	for _, line in child.written do
		if string.find(line, '"op":"attach"', 1, true) then
			attach = line
		end
	end
	assert(attach, "device attached")
	assert(string.find(attach :: string, "emulator-5554", 1, true), "attach carries the serial")
	assert(string.find(attach :: string, "8554", 1, true), "attach carries the gRPC port")

	-- The screen is never drawn inside the card: a remote window would load its own localhost.
	-- Enter opens the page through the window's link route, into a browser block beside.
	eq(kind(view(w).main, "web"), nil, "no inline screen")
	key(w, "enter")
	eq(#w.cx.opened, 1, "opened beside")
	assert(string.find(w.cx.opened[1], "^http://127%.0%.0%.1:5000/%x+/screen/android%%3APixel_8_API_35$"), "page url " .. w.cx.opened[1])

	-- s stops it through adb.
	key(w, "s")
	env.drain()
	assert(call_with(env, function(argv)
		return argv[1] == SDK .. "/platform-tools/adb" and has(argv, "emu") and has(argv, "kill")
	end), "adb emu kill")
end

-- ---------------------------------------------------------------- create sheets

do
	local w = setup()
	local env = w.env
	key(w, "n")
	env.drain()
	local v = view(w)
	local sheet = kind(v.layer, "overlay")
	assert(sheet and sheet.p.head == "新建 Android 虚拟设备", "android sheet opens")
	local last = w.cx.frames[#w.cx.frames]
	eq(last[1][2], "layer.sheet.name.input", "name field focused")
	-- No avdmanager here: the sheet offers the tools and can't submit.
	local notice = find(v.layer, function(x)
		return x.k == "empty" and x.p.title == "需要 Android 命令行工具"
	end)
	assert(notice, "tools notice")
	assert(find(notice, function(x)
		return x.k == "button" and x.p.actions and x.p.actions.click == "setup:cmdline-tools"
	end), "notice offers the install")
	local submit = find(v.layer, function(x)
		return x.k == "button" and x.p and x.p.key == "submit"
	end)
	assert(submit and submit.p.disabled, "submit disabled without avdmanager")

	-- Typing renames; Escape closes.
	local before = w.st.sheet.name.text
	key(w, "x", { text = "x" })
	eq(w.st.sheet.name.text, before .. "x", "typed into the name")
	eq(w.st.sheet.touched, true, "name no longer derived")
	key(w, "escape")
	eq(w.st.sheet, nil, "escape closes")

	-- The iOS sheet: newest runtime, an iPhone, a free name; Enter creates it.
	key(w, "n")
	w.def.event(w.st, { ev = "select", id = "layer.sheet.end", item = "ios" }, w.cx)
	v = view(w)
	eq(kind(v.layer, "overlay").p.head, "新建 iOS 模拟器", "ios sheet")
	eq(w.st.sheet.runtime, "com.apple.CoreSimulator.SimRuntime.iOS-27-2", "runtime picked")
	eq(w.st.sheet.dtype, "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro", "device type picked")
	assert(w.st.sheet.name.text ~= "iPhone 18 Pro", "name avoids the existing one")
	key(w, "enter")
	env.drain()
	local create = call_with(env, function(argv)
		return argv[1] == "xcrun" and argv[3] == "create"
	end)
	assert(create, "simctl create")
	eq((create :: { string })[5], "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro", "create type")
	eq(w.st.sheet, nil, "sheet closed after submit")
end

-- ---------------------------------------------------------------- delete confirmation

do
	local w = setup()
	local env = w.env
	key(w, "3")
	key(w, "d")
	local v = view(w)
	assert(w.st.confirm, "confirm open")
	assert(string.find(F.text(v.dock), "删除 iPhone 18 Pro？", 1, true), "confirm strip in dock")
	key(w, "escape")
	eq(w.st.confirm, nil, "escape cancels")
	assert(call_with(env, function(argv)
		return argv[3] == "delete"
	end) == nil, "nothing deleted on cancel")
	key(w, "d")
	key(w, "enter")
	env.drain()
	local del = call_with(env, function(argv)
		return argv[1] == "xcrun" and argv[3] == "delete"
	end)
	assert(del and del[4] == UDID, "simctl delete")
end

-- ---------------------------------------------------------------- other views and saving

do
	local w = setup()
	key(w, "tab")
	eq(w.st.view, "images", "tab → images")
	w.env.drain()
	local v = view(w)
	local atable = find(v.main, function(x)
		return x.k == "table" and x.p.key == "atable"
	end)
	assert(atable, "image table")
	assert(#atable.p.rows >= 1, "installed image listed without sdkmanager")
	assert(string.find(cells_text(v.main), "iOS 27.2", 1, true), "iOS runtime listed")
	key(w, "tab")
	eq(w.st.view, "setup", "tab → setup")
	v = view(w)
	local setup_text = cells_text(v.main)
	assert(string.find(setup_text, "命令行工具", 1, true), "cmdline-tools row")
	assert(string.find(setup_text, "Xcode 27.2", 1, true), "xcode row")
	key(w, "tab", { shift = true })
	eq(w.st.view, "images", "shift+tab goes back")

	w.st.filter = "ios"
	local saved = w.def.save(w.st)
	local again = setup(saved)
	eq(again.st.view, "images", "view restored")
	eq(again.st.filter, "ios", "filter restored")
end

print("test_ui: ok")
