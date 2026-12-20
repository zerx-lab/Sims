--!strict
-- "Open device screen" without a console: the window half (window.luau) asks the host half
-- (host.luau's message hook, lib/store.luau's window channel) for its devices through
-- `cx.hosts:send`, asks it to start the picked one, and opens its screen page in a browser block
-- once the bridge serves it. Also the failure paths: a boot error answered back, and no host half.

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

local UDID = "3F58139E-7447-41A7-8591-62C42033EE96"

local function list(state: string): string
	return [=[{
  "devicetypes": [
    {"productFamily":"iPhone","identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","modelIdentifier":"iPhone19,2","name":"iPhone 18 Pro"}
  ],
  "runtimes": [
    {"isAvailable":true,"version":"27.2","buildversion":"24B8117","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2","platform":"iOS","name":"iOS 27.2",
     "supportedDeviceTypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","name":"iPhone 18 Pro","productFamily":"iPhone"}]}
  ],
  "devices": {
    "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
      {"dataPath":"/sim/data","udid":"]=] .. UDID .. [=[","isAvailable":true,"deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","state":"]=] .. state .. [=[","name":"iPhone 18 Pro"}
    ]
  }
}]=]
end

type World = { env: any, win: any, booted: boolean, boot_fails: boolean }

-- A Mac with one shut-down iPhone simulator and an installed bridge; the host half serving, no
-- console open; a window with the window half loaded.
local function setup(serve: boolean): World
	local env = F.new({ env = { HOME = "/home/test", PATH = "/usr/bin:/bin" } })
	local w: World = { env = env, win = nil, booted = false, boot_fails = false }
	env.files["/data/bin/sims-bridge"] = "#!"
	env.process = function(argv: { string }, _o: any): any
		if argv[1] == "xcode-select" then
			return ok("/Applications/Xcode.app/Contents/Developer\n")
		elseif argv[1] == "xcodebuild" then
			return ok("Xcode 27.2\nBuild version 27B52\n")
		elseif argv[1] == "xcrun" and argv[3] == "list" then
			return ok(list(if w.booted then "Booted" else "Shutdown"))
		elseif argv[1] == "xcrun" and argv[3] == "boot" then
			if w.boot_fails then
				return { status = 1, stdout = "", stderr = "Unable to boot device: out of disk space", timed_out = false }
			end
			w.booted = true
			return ok("")
		end
		return ok("")
	end
	harness.fresh(env)
	if serve then
		-- As host.luau does.
		local store = require("../lib/store")
		store.serve()
		env.tern.on("message", function(ev: any)
			store.message(ev)
		end)
	end
	require("../lib/window").register()
	w.win = env.window()
	env.timer_cx = w.win.cx
	env.advance(10)
	return w
end

local function item(pick: any, label: string): any
	for _, it in pick.opts.items do
		if it.label == label then
			return it
		end
	end
	error("no picker item " .. label)
end

local function last_op(w: World): any
	return w.win.browser_ops[#w.win.browser_ops]
end

-- ---------------------------------------------------------------- off device: start, then open

do
	local w = setup(true)
	local env = w.env
	env.commands.screen.run(w.win.cx)
	eq(#w.win.picks, 0, "picker waits for the host's listing")
	env.advance(10)
	eq(w.win.sends[1].host, nil, "asks the window's current host")
	eq(w.win.sends[1].data.op, "list", "asks for the listing")
	eq(#w.win.picks, 1, "picker shows the host's listing")
	local pick = w.win.picks[1]
	local phone = item(pick, "iPhone 18 Pro")
	eq(phone.device, "ios:" .. UDID, "item carries the device id")
	assert(string.find(phone.detail, "已关闭", 1, true), "state in the detail: " .. phone.detail)
	assert(item(pick, "打开模拟器管理台").device == nil, "console entry last")

	pick.answer.settle(phone)
	eq(w.win.toasts[#w.win.toasts].text, "正在启动 iPhone 18 Pro", "start announced")
	local ask = w.win.sends[2]
	eq(ask.data.op, "open", "asks the host to open it")
	eq(ask.data.device, "ios:" .. UDID, "for the picked device")
	env.advance(1000)
	assert(w.booted, "host booted the simulator for the ask")

	-- The next poll sees it running and starts the bridge; once ready, it attaches the device.
	env.advance(2000)
	local child = env.spawns[#env.spawns]
	assert(child and child.argv[1] == "/data/bin/sims-bridge", "bridge spawned without a console")
	eq(#w.win.browser_ops, 0, "nothing opened before the page is served")
	child.out('{"ev":"ready","port":5000,"version":"0.1.0"}')
	env.advance(1000)
	local op = last_op(w)
	assert(op and op.op == "open", "screen page opened")
	assert(string.find(op.url, "^http://127%.0%.0%.1:5000/%x+/screen/"), "page url " .. op.url)
	eq(string.match(op.url, "/screen/(.+)$"), "ios%3A" .. UDID, "page of the picked device")
	eq(op.how, "beside", "docked beside")

	-- Asked again, a running device's page is focused, not opened twice.
	local opens = #w.win.browser_ops
	env.commands.screen.run(w.win.cx)
	env.advance(10)
	local again = w.win.picks[2]
	local running = item(again, "iPhone 18 Pro")
	eq(running.group, "运行中", "running group")
	again.answer.settle(running)
	env.drain()
	eq(#w.win.browser_ops, opens + 1, "only the blocks lookup")
	eq(last_op(w).op, "blocks", "looked up open blocks")
	eq(w.win.focused, w.win.browser_blocks[1].block, "existing page focused")

	-- The page's 关机 button: the bridge reports it and the host shuts the simulator down.
	local child2 = env.spawns[#env.spawns]
	child2.out('{"ev":"shutdown","id":"ios:' .. UDID .. '"}')
	env.drain()
	local stopped = false
	for _, c in env.calls do
		if c.argv[1] == "xcrun" and c.argv[3] == "shutdown" and c.argv[4] == UDID then
			stopped = true
		end
	end
	assert(stopped, "simctl shutdown after the page asked")
end

-- ---------------------------------------------------------------- links set to the default browser

do
	local w = setup(true)
	local env = w.env
	w.win.browser_refuses = {
		kind = "unsupported",
		message = "web links open in the default browser here (Settings › General › Links): open the page there",
	}
	env.commands.screen.run(w.win.cx)
	env.advance(10)
	w.win.picks[1].answer.settle(item(w.win.picks[1], "iPhone 18 Pro"))
	env.advance(3000)
	env.spawns[#env.spawns].out('{"ev":"ready","port":5000,"version":"0.1.0"}')
	env.advance(1000)
	local op = last_op(w)
	assert(op and op.op == "open" and op.how == nil, "reopened as picture-in-picture")
	eq(w.win.browser_ops[#w.win.browser_ops - 1].how, "beside", "docked open tried first")
	eq(#w.win.files_opened, 0, "not handed to the system browser")
	local block = w.win.browser_blocks[1].block
	local dock = w.win.docked[1]
	assert(dock, "picture-in-picture docked")
	eq(dock.pane, block, "the page's block docked")
	eq(dock.target, op.owner, "beside the owner")
	eq(dock.dir, "right", "to the right")
	eq(w.win.focused, block, "page focused")
	for _, t in w.win.toasts do
		assert(t.level ~= "error", "no error toast: " .. t.text)
	end

	-- Any other refusal is still reported.
	w.win.browser_refuses = { kind = "failed", message = "the browser block did not mount" }
	w.win.browser_blocks = {}
	env.commands.screen.run(w.win.cx)
	env.advance(10)
	w.win.picks[2].answer.settle(item(w.win.picks[2], "iPhone 18 Pro"))
	env.drain()
	eq(#w.win.docked, 1, "nothing docked")
	local t = w.win.toasts[#w.win.toasts]
	eq(t.text, "打开设备画面失败", "failure toasted")
end

-- ---------------------------------------------------------------- boot failure reaches the window

do
	local w = setup(true)
	local env = w.env
	w.boot_fails = true
	env.commands.screen.run(w.win.cx)
	env.advance(10)
	w.win.picks[1].answer.settle(item(w.win.picks[1], "iPhone 18 Pro"))
	env.advance(3000)
	local t = w.win.toasts[#w.win.toasts]
	eq(t.level, "error", "failure toasted")
	eq(t.text, "iPhone 18 Pro 启动失败", "failure names the device")
	assert(string.find(t.sub or "", "out of disk space", 1, true), "failure carries simctl's reason")
	eq(#w.win.browser_ops, 0, "nothing opened")
	-- The wait ended: no second toast later.
	local n = #w.win.toasts
	env.advance(10000)
	eq(#w.win.toasts, n, "wait stopped")
end

-- ---------------------------------------------------------------- no host half

do
	local w = setup(false)
	local env = w.env
	env.commands.screen.run(w.win.cx)
	env.drain()
	eq(#w.win.picks, 0, "nothing to pick from")
	local t = w.win.toasts[#w.win.toasts]
	assert(t and t.level == "error" and t.text == "模拟器未就绪", "no host reported")
end

print("window ok")
