--!strict
-- lib/ios.luau against scripted simctl/xcodebuild: list mapping, lifecycle tolerance, create,
-- detection and the long jobs (runtime download, AXe install).

local F = require("./fake_tern")
local harness = require("./harness")

local function eq(a: any, b: any, msg: string?)
	if a ~= b then
		error(`{msg or "eq"}: expected {tostring(b)}, got {tostring(a)}`, 2)
	end
end

local function ok(r: any): any
	return { status = 0, stdout = r or "", stderr = "", timed_out = false }
end

local function bad(stderr: string, status: number?): any
	return { status = status or 1, stdout = "", stderr = stderr, timed_out = false }
end

-- A fresh fake runtime with `handler(argv)` answering every process; returns the env and the module.
local function setup(handler: ((argv: { string }) -> any)?, opts: any?): (any, any)
	local env = F.new(opts)
	env.process = function(argv: { string }, _o: any): any
		if handler then
			return handler(argv)
		end
		return ok()
	end
	harness.fresh(env)
	return env, require("../lib/ios")
end

local function last(env: any): { string }
	return env.calls[#env.calls].argv
end

local function joined(argv: { string }): string
	return table.concat(argv, " ")
end

-- Trimmed `xcrun simctl list -j` of this Mac (Xcode 27.2), plus: an unavailable simulator of a runtime
-- that is no longer installed (iOS 17.0), a booted one with lastBootedAt, a booting and a stopping one
-- and a watch.
local LIST = [=[{
  "devicetypes": [
    {"productFamily":"iPhone","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","modelIdentifier":"iPhone19,2","name":"iPhone 18 Pro"},
    {"productFamily":"iPad","identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB","modelIdentifier":"iPad17,4","name":"iPad Pro 13-inch (M5)"},
    {"productFamily":"Apple Watch","identifier":"com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-12-46mm","name":"Apple Watch Series 12 (46mm)"},
    {"productFamily":"Apple TV","identifier":"com.apple.CoreSimulator.SimDeviceType.Apple-TV-4K-4th-generation-4K","modelIdentifier":"AppleTV18,1","name":"Apple TV 4K (4th generation)"},
    {"productFamily":"Apple Vision","identifier":"com.apple.CoreSimulator.SimDeviceType.Apple-Vision-Pro-4K","modelIdentifier":"RealityDevice14,1","name":"Apple Vision Pro"}
  ],
  "runtimes": [
    {"isAvailable":true,"version":"27.2","buildversion":"24B8117","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2","platform":"iOS","name":"iOS 27.2",
     "supportedDeviceTypes":[
       {"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","name":"iPhone 18 Pro","productFamily":"iPhone"},
       {"identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB","name":"iPad Pro 13-inch (M5)","productFamily":"iPad"}]},
    {"isAvailable":false,"availabilityError":"runtime image is damaged","version":"26.0","buildversion":"23A1","identifier":"com.apple.CoreSimulator.SimRuntime.watchOS-26-0","platform":"watchOS","name":"watchOS 26.0","supportedDeviceTypes":[]}
  ],
  "devices": {
    "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
      {"dataPath":"/Users/zero/Library/Developer/CoreSimulator/Devices/3F58139E-7447-41A7-8591-62C42033EE96/data","dataPathSize":1662763008,"logPath":"/Users/zero/Library/Logs/CoreSimulator/3F58139E-7447-41A7-8591-62C42033EE96","udid":"3F58139E-7447-41A7-8591-62C42033EE96","lastUsedAt":"2026-12-05T07:37:23Z","isAvailable":true,"logPathSize":335872,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","state":"Shutdown","name":"iPhone 18 Pro"},
      {"dataPath":"/Users/zero/Library/Developer/CoreSimulator/Devices/79D7C3EF-1E21-420B-A390-848AF03E29A3/data","dataPathSize":18337792,"logPath":"/Users/zero/Library/Logs/CoreSimulator/79D7C3EF-1E21-420B-A390-848AF03E29A3","udid":"79D7C3EF-1E21-420B-A390-848AF03E29A3","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB","state":"Shutdown","name":"iPad Pro 13-inch (M5)"},
      {"dataPath":"/d/BOOTED/data","dataPathSize":5,"udid":"BOOTED","lastBootedAt":"2026-12-07T16:20:25+08:00","lastUsedAt":"2026-01-01T00:00:00Z","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","state":"Booted","name":"Booted one"},
      {"udid":"BOOTING","isAvailable":true,"lastUsedAt":"0001-01-01T00:00:00Z","deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","state":"Booting","name":"Booting one"},
      {"udid":"STOPPING","isAvailable":true,"lastBootedAt":"2026-12-07T08:20:25.123Z","deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","state":"Shutting Down","name":"Stopping one"},
      {"udid":"CREATING","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","state":"Creating","name":"Creating one"}
    ],
    "com.apple.CoreSimulator.SimRuntime.iOS-17-0": [
      {"dataPath":"/d/OLD/data","dataPathSize":1,"udid":"OLD","isAvailable":false,"availabilityError":"runtime profile not found using \"System\" match policy","deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-14","state":"Shutdown","name":"iPhone 14"}
    ],
    "com.apple.CoreSimulator.SimRuntime.watchOS-26-0": [
      {"udid":"WATCH","isAvailable":false,"availabilityError":"runtime image is damaged","deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-12-46mm","state":"Shutdown","name":"Watch"}
    ]
  }
}]=]

local function listed(env: any, ios: any): ({ any }, { any }, { any })
	local d, r, t, err
	ios.list(function(...)
		d, r, t, err = ...
	end)
	env.drain()
	assert(err == nil, tostring(err))
	return d :: { any }, r :: { any }, t :: { any }
end

do -- list: one simctl call; devices, runtimes and device types mapped
	local env, ios = setup(function(argv)
		eq(joined(argv), "xcrun simctl list -j", "one list call")
		return ok(LIST)
	end)
	local devices, runtimes, dtypes = listed(env, ios)
	eq(#env.calls, 1)
	eq(env.calls[1].opts.env.PATH ~= nil, true, "login-like PATH")

	local by: { [string]: any } = {}
	for _, d in devices do
		by[d.udid] = d
	end
	eq(#devices, 8)

	local pro = by["3F58139E-7447-41A7-8591-62C42033EE96"]
	eq(pro.id, "ios:3F58139E-7447-41A7-8591-62C42033EE96")
	eq(pro.platform, "ios")
	eq(pro.name, "iPhone 18 Pro")
	eq(pro.state, "off")
	eq(pro.os, "iOS 27.2")
	eq(pro.runtime, "com.apple.CoreSimulator.SimRuntime.iOS-27-2")
	eq(pro.model, "iPhone 18 Pro")
	eq(pro.family, "phone")
	eq(pro.screen, nil)
	eq(pro.size, 1662763008)
	eq(pro.path, "/Users/zero/Library/Developer/CoreSimulator/Devices/3F58139E-7447-41A7-8591-62C42033EE96/data")
	eq(pro.available, true)
	eq(pro.error, nil)
	eq(pro.last_used, 1796456243, "lastUsedAt 2026-12-05T07:37:23Z")

	local pad = by["79D7C3EF-1E21-420B-A390-848AF03E29A3"]
	eq(pad.family, "tablet")
	eq(pad.model, "iPad Pro 13-inch (M5)")
	eq(pad.last_used, nil, "never booted")

	-- states
	eq(by.BOOTED.state, "on")
	eq(by.BOOTING.state, "booting")
	eq(by.STOPPING.state, "stopping")
	eq(by.CREATING.state, "off")

	-- ISO dates: offset, fraction, and simctl's year-1 "never"
	eq(by.BOOTED.last_used, 1796631625, "lastBootedAt wins, +08:00 offset applied")
	eq(by.STOPPING.last_used, 1796631625, "fraction ignored")
	eq(by.BOOTING.last_used, nil, "0001-01-01 is never")

	-- unavailable simulator whose runtime is gone: os derived from the runtime key
	local old = by.OLD
	eq(old.available, false)
	eq(old.error, 'runtime profile not found using "System" match policy')
	eq(old.os, "iOS 17.0")
	eq(old.runtime, "com.apple.CoreSimulator.SimRuntime.iOS-17-0")
	eq(old.model, "iPhone 14", "type missing from the list: name from its id")
	eq(old.family, "phone")

	-- unavailable runtime listed: the simulator still gets its name
	eq(by.WATCH.family, "watch")
	eq(by.WATCH.os, "watchOS 26.0")
	eq(by.WATCH.available, false)

	-- runtimes
	eq(#runtimes, 2)
	local rt = runtimes[1]
	eq(rt.id, "com.apple.CoreSimulator.SimRuntime.iOS-27-2")
	eq(rt.name, "iOS 27.2")
	eq(rt.platform, "iOS")
	eq(rt.version, "27.2")
	eq(rt.build, "24B8117")
	eq(rt.available, true)
	eq(rt.error, nil)
	eq(#rt.types, 2)
	eq(rt.types[2], "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB")
	eq(runtimes[2].available, false)
	eq(runtimes[2].error, "runtime image is damaged")

	-- device types
	eq(#dtypes, 5)
	eq(dtypes[1].id, "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro")
	eq(dtypes[1].name, "iPhone 18 Pro")
	eq(dtypes[1].family, "iphone")
	eq(dtypes[1].model, "iPhone19,2")
	eq(dtypes[2].family, "ipad")
	eq(dtypes[3].family, "watch")
	eq(dtypes[3].model, nil)
	eq(dtypes[4].family, "tv")
	eq(dtypes[5].family, "vision")
end

do -- list: failures are messages
	local env, ios = setup(function()
		return bad("xcrun: error: unable to find utility \"simctl\", not a developer tool or in PATH")
	end)
	local d, err
	ios.list(function(devices, _r, _t, e)
		d, err = devices, e
	end)
	env.drain()
	eq(d, nil)
	assert(string.find(err :: string, "读取模拟器列表失败", 1, true), err)
	assert(string.find(err :: string, "unable to find utility", 1, true), err)

	local env2, ios2 = setup(function()
		return ok("not json")
	end)
	local err2
	ios2.list(function(_d, _r, _t, e)
		err2 = e
	end)
	env2.drain()
	eq(err2, "无法解析模拟器列表")
end

do -- boot / shutdown tolerate the state they ask for
	local booted = "An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=405):\nUnable to boot device in current state: Booted\n"
	local down = "An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=405):\nUnable to shutdown device in current state: Shutdown\n"
	local env, ios = setup(function(argv)
		if argv[3] == "boot" and argv[4] == "BOOTED" then
			return bad(booted, 149)
		elseif argv[3] == "shutdown" and argv[4] == "DOWN" then
			return bad(down, 149)
		elseif argv[4] == "MISSING" then
			return bad("An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=404):\nInvalid device: MISSING\n", 164)
		end
		return ok()
	end)
	local results: { [string]: any } = {}
	local function record(name: string)
		return function(err: string?)
			results[name] = if err == nil then "ok" else err
		end
	end
	ios.boot("FRESH", record("boot"))
	eq(joined(last(env)), "xcrun simctl boot FRESH")
	ios.boot("BOOTED", record("boot again"))
	ios.shutdown("UP", record("shutdown"))
	eq(joined(last(env)), "xcrun simctl shutdown UP")
	ios.shutdown("DOWN", record("shutdown again"))
	ios.boot("MISSING", record("boot missing"))
	ios.shutdown("MISSING", record("shutdown missing"))
	env.drain()
	eq(results["boot"], "ok")
	eq(results["boot again"], "ok", "already booted is success")
	eq(results["shutdown"], "ok")
	eq(results["shutdown again"], "ok", "already shut down is success")
	eq(results["boot missing"], "启动模拟器失败：Invalid device: MISSING", "boilerplate line dropped")
	eq(results["shutdown missing"], "关闭模拟器失败：Invalid device: MISSING")
end

do -- the other lifecycle calls: argv, errors, timeout
	local env, ios = setup(function(argv)
		if argv[3] == "erase" then
			return bad("Unable to erase contents and settings in current state: Booted")
		elseif argv[3] == "delete" and argv[4] == "SLOW" then
			return { status = -1, stdout = "", stderr = "", timed_out = true }
		end
		return ok()
	end)
	local out: { [string]: any } = {}
	ios.erase("U", function(e)
		out.erase = e
	end)
	env.drain()
	eq(out.erase, "抹掉模拟器失败：Unable to erase contents and settings in current state: Booted")
	ios.delete("U", function(e)
		out.delete = e or "ok"
	end)
	eq(joined(last(env)), "xcrun simctl delete U")
	ios.delete("SLOW", function(e)
		out.slow = e
	end)
	ios.rename("U", "My Phone", function(e)
		out.rename = e or "ok"
	end)
	eq(joined(last(env)), "xcrun simctl rename U My Phone")
	eq(last(env)[5], "My Phone", "name stays one argument")
	ios.rename("U", "  ", function(e)
		out.blank = e
	end)
	ios.delete_unavailable(function(e)
		out.unavailable = e or "ok"
	end)
	eq(joined(last(env)), "xcrun simctl delete unavailable")
	env.drain()
	eq(out.delete, "ok")
	eq(out.slow, "删除模拟器超时")
	eq(out.rename, "ok")
	eq(out.blank, "名称不能为空")
	eq(out.unavailable, "ok")
end

do -- create: argv, UDID parsed from stdout, junk output and tool errors reported
	local env, ios = setup(function(argv)
		if argv[4] == "Boom" then
			return bad("Invalid device type: nope.type", 2)
		elseif argv[4] == "Odd" then
			return ok("created, no id\n")
		end
		return ok("94372C36-1691-4166-9455-E2D54CFAD7FA\n")
	end)
	local udid, err
	ios.create("My Phone", "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro", "com.apple.CoreSimulator.SimRuntime.iOS-27-2", function(u, e)
		udid, err = u, e
	end)
	env.drain()
	eq(joined(last(env)), "xcrun simctl create My Phone com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro com.apple.CoreSimulator.SimRuntime.iOS-27-2")
	eq(#last(env), 6, "name is one argument")
	eq(udid, "94372C36-1691-4166-9455-E2D54CFAD7FA")
	eq(err, nil)

	ios.create("Boom", "nope.type", "rt", function(u, e)
		udid, err = u, e
	end)
	env.drain()
	eq(udid, nil)
	eq(err, "创建模拟器失败：Invalid device type: nope.type")
	ios.create("Odd", "t", "rt", function(u, e)
		udid, err = u, e
	end)
	env.drain()
	eq(udid, nil)
	eq(err, "创建模拟器失败：未返回设备 ID")
	ios.create("", "t", "rt", function(u, e)
		udid, err = u, e
	end)
	eq(err, "名称不能为空")

	ios.clone("SRC", "Copy", function(u, e)
		udid, err = u, e
	end)
	env.drain()
	eq(joined(last(env)), "xcrun simctl clone SRC Copy")
	eq(udid, "94372C36-1691-4166-9455-E2D54CFAD7FA")
end

do -- default_name
	local _, ios = setup()
	eq(ios.default_name("iPhone 18 Pro", {}), "iPhone 18 Pro")
	eq(ios.default_name("iPhone 18 Pro", { "iPhone 17", "iPhone 18 Pro" }), "iPhone 18 Pro (2)")
	eq(ios.default_name("iPhone 18 Pro", { "iPhone 18 Pro", "iPhone 18 Pro (2)" }), "iPhone 18 Pro (3)")
	eq(ios.default_name("iPhone 18 Pro", { "iPhone 18 Pro (2)" }), "iPhone 18 Pro", "only the plain name counts as taken")
end

do -- supported follows the OS
	local env, ios = setup()
	eq(ios.supported(), true)
	env.tern.runtime.os = "linux"
	eq(ios.supported(), false)
	local x
	ios.detect(function(v)
		x = v
	end)
	eq(x.simctl, false, "no detection off macOS")
	eq(#env.calls, 0)
end

local DEV = "/Applications/Xcode.app/Contents/Developer"
local function xcode_answers(argv: { string }): any
	local cmd = joined(argv)
	if cmd == "xcode-select -p" then
		return ok(DEV .. "\n")
	elseif cmd == "xcodebuild -version" then
		return ok("Xcode 27.2\nBuild version 27B52\n")
	elseif cmd == "xcrun simctl help" then
		return ok("usage: simctl ...")
	elseif argv[2] == "--version" then
		return ok("v2.2.0\n")
	end
	return bad("unexpected " .. cmd)
end

local function detected(env: any, ios: any): any
	local x, n = nil, 0
	ios.detect(function(v)
		x = v
		n += 1
	end)
	env.drain()
	eq(n, 1, "detect calls back once")
	return x
end

do -- detect: DeviceHub and AXe present
	local env, ios = setup(xcode_answers)
	env.files["/Applications/Xcode.app/Contents/Applications/DeviceHub.app/Contents/Info.plist"] = "x"
	env.files["/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app/Contents/Info.plist"] = "x"
	env.files["/opt/homebrew/bin/axe"] = ""
	env.files["/opt/homebrew/bin/brew"] = ""
	local x = detected(env, ios)
	eq(x.developer, DEV)
	eq(x.version, "Xcode 27.2")
	eq(x.build, "27B52")
	eq(x.simctl, true)
	eq(x.viewer, "/Applications/Xcode.app/Contents/Applications/DeviceHub.app", "DeviceHub wins over Simulator")
	eq(x.axe, "/opt/homebrew/bin/axe")
	eq(x.axe_version, "2.2.0")
	eq(x.brew, "/opt/homebrew/bin/brew")
end

do -- detect: older Xcode with Simulator.app, no AXe, no Homebrew
	local env, ios = setup(xcode_answers)
	env.files["/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app/Contents/Info.plist"] = "x"
	local x = detected(env, ios)
	eq(x.viewer, "/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app")
	eq(x.axe, nil)
	eq(x.axe_version, nil)
	eq(x.brew, nil)
	eq(x.simctl, true)
	for _, c in env.calls do
		assert(c.argv[1] ~= "axe" and not string.find(c.argv[1], "axe", 1, true), "AXe is not run when missing")
	end
end

do -- detect: no Xcode at all never touches the xcodebuild/xcrun shims
	local env, ios = setup(function(argv)
		if argv[1] == "xcode-select" then
			return bad("xcode-select: error: unable to get active developer directory", 2)
		end
		return bad("must not run: " .. joined(argv))
	end)
	local x = detected(env, ios)
	eq(x.developer, nil)
	eq(x.simctl, false)
	eq(x.viewer, nil)
	eq(x.version, nil)
	eq(#env.calls, 1)
end

do -- detect: Command Line Tools only
	local env, ios = setup(function(argv)
		local cmd = joined(argv)
		if cmd == "xcode-select -p" then
			return ok("/Library/Developer/CommandLineTools\n")
		end
		return bad("xcrun: error: unable to find utility \"simctl\", not a developer tool or in PATH")
	end)
	local x = detected(env, ios)
	eq(x.developer, "/Library/Developer/CommandLineTools")
	eq(x.simctl, false)
	eq(x.version, nil)
	eq(x.viewer, nil)
end

do -- open_viewer
	local env, ios = setup()
	local x = { simctl = true, viewer = "/Applications/Xcode.app/Contents/Applications/DeviceHub.app" }
	local out: { [string]: any } = {}
	ios.open_viewer(x, "U1", function(e)
		out.hub = e or "ok"
	end)
	eq(joined(last(env)), "open -a /Applications/Xcode.app/Contents/Applications/DeviceHub.app", "DeviceHub has no device argument")
	local old = { simctl = true, viewer = "/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app" }
	ios.open_viewer(old, "U1", function(e)
		out.sim = e or "ok"
	end)
	eq(joined(last(env)), "open -a /Applications/Xcode.app/Contents/Developer/Applications/Simulator.app --args -CurrentDeviceUDID U1")
	ios.open_viewer(old, nil, function(e)
		out.sim_plain = e or "ok"
	end)
	eq(joined(last(env)), "open -a /Applications/Xcode.app/Contents/Developer/Applications/Simulator.app")
	ios.open_viewer({ simctl = false }, "U1", function(e)
		out.none = e or "ok"
	end)
	env.drain()
	eq(#env.calls, 3, "no viewer: nothing runs")
	eq(out.hub, "ok")
	eq(out.sim, "ok")
	eq(out.sim_plain, "ok")
	eq(out.none, "未找到 Xcode 的模拟器窗口应用（DeviceHub / Simulator）")
end

do -- device tools: argv and replies
	local env, ios = setup(function(argv)
		if argv[3] == "ui" and #argv == 5 then
			return ok("dark\n")
		end
		return ok()
	end)
	local got: { any } = {}
	local function rec(err: string?)
		table.insert(got, err or "ok")
	end
	ios.install_app("U", "/tmp/My App.app", rec)
	eq(joined(last(env)), "xcrun simctl install U /tmp/My App.app")
	eq(#last(env), 5)
	ios.open_url("U", "https://example.com", rec)
	eq(joined(last(env)), "xcrun simctl openurl U https://example.com")
	ios.screenshot("U", "/tmp/a b.png", rec)
	eq(joined(last(env)), "xcrun simctl io U screenshot --type=png /tmp/a b.png")
	ios.set_appearance("U", true, rec)
	eq(joined(last(env)), "xcrun simctl ui U appearance dark")
	ios.set_appearance("U", false, rec)
	eq(joined(last(env)), "xcrun simctl ui U appearance light")
	ios.status_bar("U", true, rec)
	eq(
		joined(last(env)),
		"xcrun simctl status_bar U override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100"
	)
	ios.status_bar("U", false, rec)
	eq(joined(last(env)), "xcrun simctl status_bar U clear")
	local dark, aerr
	ios.appearance("U", function(d, e)
		dark, aerr = d, e
	end)
	eq(joined(last(env)), "xcrun simctl ui U appearance")
	env.drain()
	eq(#got, 7)
	for _, g in got do
		eq(g, "ok")
	end
	eq(dark, true)
	eq(aerr, nil)
end

do -- appearance: light, and answers that aren't a style
	local answer = "light\n"
	local env, ios = setup(function()
		return ok(answer)
	end)
	local res: { any } = {}
	local function ask()
		ios.appearance("U", function(d, e)
			table.insert(res, { d = d, e = e })
		end)
		env.drain()
	end
	ask()
	eq(res[1].d, false)
	answer = "unsupported\n"
	ask()
	eq(res[2].d, nil)
	eq(res[2].e, "无法读取外观（unsupported）")
end

local PROGRESS = "Downloading iOS 27.2 Simulator (24B8117): "

do -- download_runtime: progress from \r-drawn percentages, lines, done once
	local env, ios = setup()
	local progress: { any } = {}
	local lines: { string } = {}
	local dones: { any } = {}
	ios.download_runtime("iOS", {
		progress = function(p, msg)
			table.insert(progress, { p = p, msg = msg })
		end,
		line = function(text)
			table.insert(lines, text)
		end,
		done = function(err)
			table.insert(dones, err or "ok")
		end,
	})
	eq(#env.spawns, 1)
	local child = env.spawns[1]
	eq(joined(child.argv), "xcodebuild -downloadPlatform iOS")
	eq(child.opts.split, "chunks")
	eq(child.opts.env.PATH ~= nil, true)

	child.out("Finding content...\n")
	child.out(PROGRESS .. "1.5% (50 MB of 3.2 GB)\r")
	child.out(PROGRESS .. "12.0% (400")
	child.out(" MB of 3.2 GB)\r" .. PROGRESS .. "12.0% (400 MB of 3.2 GB)\r")
	child.out(PROGRESS .. "100.0% (3.2 GB of 3.2 GB)\r\nInstalling...\n")
	eq(#dones, 0)
	child.out("Done")
	child.finish(0)
	eq(#progress >= 3, true)
	eq(progress[1].p, 0.015)
	eq(progress[1].msg, PROGRESS .. "1.5% (50 MB of 3.2 GB)")
	eq(progress[2].p, 0.12, "a line split across chunks is joined")
	eq(progress[3].p, 1, "repeated percentage is not reported twice")
	eq(progress[#progress].p, 1)
	eq(table.concat(lines, "|"), "Finding content...|Installing...|Done")
	eq(#dones, 1)
	eq(dones[1], "ok")
end

do -- download_runtime: failure reports the tool's last lines; a late exit after done is ignored
	local env, ios = setup()
	local dones: { any } = {}
	ios.download_runtime("xrOS", {
		done = function(err)
			table.insert(dones, err or "ok")
		end,
	})
	local child = env.spawns[1]
	eq(joined(child.argv), "xcodebuild -downloadPlatform visionOS")
	child.err("xcodebuild: error: Failed fetching catalog for assetType (com.apple.MobileAsset.iOSSimulatorRuntime)\n")
	child.out(PROGRESS .. "30.0%\r")
	child.finish(70)
	eq(dones[1], "下载 visionOS 运行时失败：xcodebuild: error: Failed fetching catalog for assetType (com.apple.MobileAsset.iOSSimulatorRuntime)")
	child.finish(0)
	eq(#dones, 1)

	local env2, ios2 = setup()
	local d2: any
	ios2.download_runtime("iOS", {
		done = function(err)
			d2 = err
		end,
	})
	env2.spawns[1].finish(1)
	eq(d2, "下载 iOS 运行时失败（退出码 1）")
end

do -- download_runtime: cancel kills the child and finishes once with 已取消
	local env, ios = setup()
	local dones: { any } = {}
	local progress = 0
	local cancel = ios.download_runtime("iOS", {
		progress = function()
			progress += 1
		end,
		done = function(err)
			table.insert(dones, err or "ok")
		end,
	})
	local child = env.spawns[1]
	child.out(PROGRESS .. "40.0%\r")
	cancel()
	eq(child.killed, "terminate")
	eq(#dones, 1)
	eq(dones[1], "已取消")
	child.finish(-1)
	cancel()
	eq(#dones, 1, "done runs once")
	eq(progress, 1)

	-- cancel after a normal finish does nothing
	local env2, ios2 = setup()
	local d2: { any } = {}
	local cancel2 = ios2.download_runtime("iOS", {
		done = function(err)
			table.insert(d2, err or "ok")
		end,
	})
	env2.spawns[1].finish(0)
	cancel2()
	eq(env2.spawns[1].killed, nil)
	eq(d2[1], "ok")
	eq(#d2, 1)
end

do -- install_axe
	local env, ios = setup()
	local dones: { any } = {}
	local lines: { string } = {}
	ios.install_axe("/opt/homebrew/bin/brew", {
		line = function(t)
			table.insert(lines, t)
		end,
		done = function(err)
			table.insert(dones, err or "ok")
		end,
	})
	local child = env.spawns[1]
	eq(joined(child.argv), "/opt/homebrew/bin/brew install cameroncooke/axe/axe")
	eq(child.opts.env.HOMEBREW_NO_ENV_HINTS, "1")
	child.out("==> Fetching cameroncooke/axe/axe\n")
	child.out("==> Pouring axe--2.2.0.arm64_tahoe.bottle.tar.gz\n")
	child.finish(0)
	eq(#lines, 2)
	eq(lines[1], "==> Fetching cameroncooke/axe/axe")
	eq(dones[1], "ok")

	local env2, ios2 = setup()
	local d2: any
	ios2.install_axe("/opt/homebrew/bin/brew", {
		done = function(err)
			d2 = err
		end,
	})
	env2.spawns[1].err("Error: No available tap cameroncooke/axe.\n")
	env2.spawns[1].finish(1)
	eq(d2, "安装 AXe失败：Error: No available tap cameroncooke/axe.")
end

print("test_ios ok")
