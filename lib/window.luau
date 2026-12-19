--!strict
-- The window half (window.luau registers it): the palette commands, and the link route that
-- shows a device's screen page (served by sims-bridge on 127.0.0.1) in a browser block docked
-- beside the pane instead of the system browser. A browser block stays live while the console
-- has the keyboard, which an inline `web` node does not.
--
-- "Open device screen" works without a console: the host half (lib/store.luau) keeps the device
-- list in kv "live" and answers asks written to kv "ask", so this half picks a device from the
-- list, asks the host to start it when it is off, and opens its page once the bridge serves it.

local M = {}

local KIND = "sims.console"
local LIVE_KEY = "live"
local ASK_KEY = "ask"
local TICK_MS = 400
-- How long to wait for the host to answer a first listing, and for a device to boot.
local ACK_WAIT_MS = 4000
local BOOT_WAIT_MS = 5 * 60 * 1000

type LiveDevice = {
	id: string,
	name: string,
	platform: string,
	os: string,
	model: string,
	state: string,
	available: boolean,
	url: string?,
}

type Live = {
	devices: { LiveDevice },
	bridge: string?,
	bridge_error: string?,
	notice: { seq: number, level: ToastLevel, text: string, sub: string? }?,
	ack: number?,
}

-- Focuses the console if one is open in this session, else opens one in a split to the right of
-- the focused pane.
local function open_console(cx: WindowCx)
	for _, p in cx.session:panes() do
		if p.block == KIND then
			cx.layout:focus(p.pane)
			return
		end
	end
	if cx:new_block(KIND, {}, "beside") == nil then
		cx:toast("error", "模拟器未就绪", "当前主机没有加载 sims 插件")
	end
end

-- Shows a screen page in a browser block beside `owner`, focusing the one already showing it.
-- With Settings › General › Links set to the default browser, Tern refuses docked browser blocks
-- (kind "unsupported") but still opens a picture-in-picture one, so the page opens that way and
-- is docked beside `owner`: it stays in Tern either way.
local function show_screen(cx: WindowCx, url: string, owner: number?)
	cx.browser:call({ op = "blocks" }):next(function(result, _err, cx2)
		if cx2 == nil then
			return
		end
		local ok = if result then result.ok else nil
		local blocks = if ok then ok.blocks or ok else nil
		if type(blocks) == "table" then
			for _, b in blocks do
				if type(b) == "table" and b.url == url and type(b.block) == "number" then
					cx2.layout:focus(b.block)
					return
				end
			end
		end
		cx2.browser:call({ op = "open", owner = owner, url = url, how = "beside" }):next(function(r, err, cx3)
			if cx3 == nil then
				return
			end
			local e = if r then r.error else nil
			if err == nil and e and e.kind == "unsupported" and owner ~= nil then
				cx3.browser:call({ op = "open", owner = owner, url = url }):next(function(r2, err2, cx4)
					if cx4 == nil then
						return
					end
					local block = if r2 and r2.ok then r2.ok.block else nil
					if type(block) == "number" then
						cx4.layout:dock(block, owner, "right", { focus = true })
						return
					end
					cx4:toast("error", "打开设备画面失败", err2 or (if r2 and r2.error then r2.error.message else nil))
				end)
				return
			end
			local failure = err or (if e then e.message else nil)
			if failure then
				cx3:toast("error", "打开设备画面失败", failure)
			end
		end)
	end)
end

local function live(): Live?
	local ok, v = pcall(tern.kv.get, LIVE_KEY)
	if ok and type(v) == "table" and type(v.devices) == "table" then
		return v :: Live
	end
	return nil
end

local function find(snap: Live?, id: string): LiveDevice?
	if snap then
		for _, d in snap.devices do
			if d.id == id then
				return d
			end
		end
	end
	return nil
end

-- Writes an ask for the host; its id comes back as `ack` in "live" once answered.
local function ask(op: string, device: string?): number
	local id = os.time() * 1000 + math.random(0, 999)
	pcall(tern.kv.set, ASK_KEY, { id = id, op = op, device = device })
	return id
end

-- Calls `step` with a fresh cx and "live" every TICK_MS until it returns true; `expired` once
-- `ms` passed without that.
local function poll(ms: number, step: (cx: WindowCx, snap: Live?) -> boolean, expired: (cx: WindowCx) -> ())
	local deadline = tern.now() + ms
	local function tick(cx: WindowCx?)
		if cx == nil or step(cx, live()) then
			return
		end
		if tern.now() >= deadline then
			expired(cx)
			return
		end
		tern.timer(TICK_MS, tick)
	end
	tern.timer(TICK_MS, tick)
end

-- Opens a device's screen, asking the host to start the device (or attach it to the bridge)
-- first when its page isn't served yet.
local function launch(cx: WindowCx, id: string)
	local snap = live()
	local d = find(snap, id)
	if d == nil then
		cx:toast("error", "找不到这台设备", "它可能已被删除")
		return
	end
	if not d.available then
		cx:toast("error", d.name .. " 无法启动", "缺少它的系统镜像或运行时，去模拟器管理台处理")
		return
	end
	if d.url then
		show_screen(cx, d.url, cx.session:focused())
		return
	end
	local name = d.name
	local seen = if snap and snap.notice then snap.notice.seq else 0
	ask("open", id)
	cx:toast("info", (if d.state == "off" then "正在启动 " else "正在连接 ") .. name, "画面就绪后在旁边打开")
	poll(BOOT_WAIT_MS, function(cx2, now)
		if now == nil then
			return false
		end
		local n = now.notice
		if n and n.seq > seen and n.level == "error" then
			cx2:toast("error", n.text, n.sub)
			return true
		end
		if now.bridge == "error" then
			cx2:toast("error", "画面组件不可用", now.bridge_error)
			return true
		end
		local x = find(now, id)
		if x and x.url then
			show_screen(cx2, x.url, cx2.session:focused())
			return true
		end
		return false
	end, function(cx2)
		cx2:toast("error", "等待 " .. name .. " 的画面超时", "去模拟器管理台查看它的状态")
	end)
end

local STATE_WORD: { [string]: string } = {
	on = "运行中",
	booting = "启动中…",
	stopping = "关闭中…",
	off = "已关闭",
}

local function rank(d: LiveDevice): number
	if not d.available then
		return 3
	end
	return if d.state == "on" then 0 elseif d.state == "off" then 2 else 1
end

local function choose(cx: WindowCx, snap: Live)
	-- Decoded JSON arrays refuse table.clone: copy by hand.
	local list: { LiveDevice } = {}
	local order: { [LiveDevice]: number } = {}
	for i, d in snap.devices do
		list[i] = d
		order[d] = i
	end
	table.sort(list, function(a, b)
		local ra, rb = rank(a), rank(b)
		if ra ~= rb then
			return ra < rb
		end
		return order[a] < order[b]
	end)
	local items: { PickItem } = {}
	for _, d in list do
		local state = if d.available then STATE_WORD[d.state] or d.state else "不可用"
		table.insert(items, {
			label = d.name,
			detail = d.os .. " · " .. state,
			group = if d.state == "on" then "运行中" else "其他设备（选中即启动）",
			icon = if d.platform == "android" then "mi-android" else "vibrate",
			device = d.id,
		})
	end
	table.insert(items, { label = "打开模拟器管理台", detail = "新建、删除、系统镜像与环境", group = "管理", icon = "dock-right" })
	cx:pick({ items = items, placeholder = "打开哪台设备的画面", icon = "vibrate", action = "打开" }):next(
		function(item, _err, cx2)
			if item == nil or cx2 == nil then
				return
			end
			if type(item.device) == "string" then
				launch(cx2, item.device)
			else
				open_console(cx2)
			end
		end
	)
end

-- The picker, from the list the host last wrote; with none yet, after the host's first answer.
local function open_screen(cx: WindowCx)
	local id = ask("refresh", nil)
	local snap = live()
	if snap then
		choose(cx, snap)
		return
	end
	poll(ACK_WAIT_MS, function(cx2, now)
		if now and now.ack == id then
			choose(cx2, now)
			return true
		end
		return false
	end, function(cx2)
		cx2:toast("error", "模拟器未就绪", "当前主机没有加载 sims 插件")
	end)
end

-- A device page: http://127.0.0.1:<port>/<token>/screen/<device id>, without `?embed=1`.
local function is_screen_page(url: string): boolean
	return string.match(url, "^http://127%.0%.0%.1:%d+/%x+/screen/[^?#]+$") ~= nil
end

function M.register()
	tern.command({
		id = "screen",
		title = "Sims 模拟器：打开设备画面",
		icon = "vibrate",
		run = open_screen,
	})

	tern.command({
		id = "open",
		title = "Sims 模拟器：打开管理台",
		icon = "vibrate",
		run = open_console,
	})

	tern.route.link(function(req: LinkRequest, cx: WindowCx): RouteDecision?
		if not is_screen_page(req.url) then
			return nil
		end
		show_screen(cx, req.url, req.pane)
		return { handled = true }
	end)
end

return M
