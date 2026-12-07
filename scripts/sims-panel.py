#!/usr/bin/env python3
"""Open the Sims console in the Tern window displaying this process's pane."""

import argparse
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path


SIDES = {"left": "left-of", "right": "right-of", "up": "above", "down": "below"}


def ctl(*args, endpoint=None):
    route = ["--control", endpoint] if endpoint else []
    result = subprocess.run(["tern", "ctl", *route, *args], capture_output=True, text=True)
    if result.returncode:
        raise SystemExit(result.stderr.strip() or result.stdout.strip() or "tern ctl failed")
    reply = json.loads(result.stdout)
    if reply.get("ok") is not True:
        raise SystemExit(reply.get("error") or "Tern rejected the command")
    return reply


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("side", nargs="?", choices=SIDES, help="place the console beside the calling pane")
    args = parser.parse_args()
    anchor = os.getenv("TERN_PANE")
    if not anchor or not os.getenv("TERN_PANE_SOCKET"):
        endpoint = Path(tempfile.mkdtemp(prefix="sims-", dir="/tmp")) / "ctl"
        subprocess.Popen(["tern", "--control", str(endpoint), os.getcwd()],
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True)
        deadline = time.monotonic() + 15
        while not endpoint.is_socket():
            if time.monotonic() >= deadline:
                parser.exit(1, f"Tern 桌面窗口未建立控制端点 {endpoint}\n")
            time.sleep(0.1)
        def desktop(*words):
            return ctl(*words, endpoint=str(endpoint))

        desktop("plugins", "run", "plugin.sims.open")
        desktop("plugins", "expect", '"模拟器"')
        if args.side:
            desktop("move-pane", args.side)
        desktop("plugins", "expect", '"模拟器"')
        print(json.dumps({"pane": desktop("state")["focused"]["id"],
                          "control": str(endpoint), "side": args.side}))
        return

    ctl("plugins", "run", "plugin.sims.open")
    ctl("plugins", "expect", '"模拟器"')
    pane = ctl("state")["focused"]["id"]
    if args.side:
        if str(pane) == anchor:
            parser.exit(1, "不能把管理台移到自身旁边。\n")
        subprocess.run(["tern", "move", str(pane), SIDES[args.side], anchor], check=True)
        subprocess.run(["tern", "focus", str(pane)], check=True)
        ctl("plugins", "expect", '"模拟器"')
        if ctl("state")["focused"]["id"] != pane:
            parser.exit(1, "目标窗口的焦点已改变。\n")
    print(json.dumps({"pane": pane, "anchor": anchor, "side": args.side}))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
        sys.exit(f"sims-panel: {error}")
