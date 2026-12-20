--!strict
-- Host half: the `sims.console` block (lib/ui.luau) over the shared model (lib/store.luau),
-- which also answers the window half's `cx.hosts:send` asks through the message hook (see
-- store's window channel), from a window on this machine or on another one.
-- A reload or switch-off stops the model's timers, its running jobs and the screen bridge;
-- emulators and simulators are launched detached and keep running.

local ui = require("./lib/ui")
local store = require("./lib/store")

tern.block.define("console", ui.def)
store.serve()

tern.on("message", function(ev: HostMessage)
	store.message(ev)
end)

tern.on("unload", function()
	store.shutdown()
end)
