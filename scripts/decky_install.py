#!/usr/bin/env python3
"""Install a plugin zip on a Steam Deck (or any Decky device) through Decky
Loader's own installer, the same path as "Install plugin from URL".

No sudo and no rsync into the root-owned plugins dir: Decky downloads the zip
and installs it as it would from the store. Steps:

1. Serve the zip from this machine on its LAN address (or use --url).
2. Tunnel to Steam's CEF debugger on the device (ssh -L <port>:localhost:8080).
3. In SharedJSContext: DeckyBackend.call("utilities/install_plugin", url,
   name, version, "", 2), take the request id from the
   "loader/add_plugin_install_prompt" event, confirm it with
   "utilities/confirm_plugin_install", then close Decky's leftover dialog
   (its Cancel button lives in the Big Picture window's document).
4. Read <plugin dir>/.build-commit over ssh and compare with --expect-commit.

Refuses while a game is running unless --force. Verified on Decky
4.0.0-pre1/pre2 on a Steam Deck and Bazzite (2026-12). Kept identical in
decky-trailer-tv and decky-proton-pulse.

Usage:
  python3 scripts/decky_install.py --host deck@steamdeck --zip plugin.zip
  python3 scripts/decky_install.py --host deck@steamdeck --url https://.../plugin.zip
"""
from __future__ import annotations

import argparse
import asyncio
import functools
import http.server
import json
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import zipfile
from pathlib import Path

import aiohttp

DEBUGGER_PORT_ON_DEVICE = 8080
INSTALL_TYPE_OVERWRITE = 2  # Decky's InstallType.OVERWRITE

INSTALL_JS = """
(async () => {
  const B = window.DeckyBackend;
  if (!B) return JSON.stringify({ ok: false, error: "DeckyBackend not found (is Decky Loader running?)" });
  const running = (window.SteamUIStore?.RunningApps || []).map((a) => a.appid);
  if (running.length && !%(force)s) return JSON.stringify({ ok: false, error: "a game is running", running });
  let rid = null;
  const onPrompt = (...a) => { rid = a[2]; };
  B.addEventListener("loader/add_plugin_install_prompt", onPrompt);
  try {
    await B.call("utilities/install_plugin", %(url)s, %(name)s, %(version)s, "", %(itype)d);
    for (let i = 0; i < 120 && rid == null; i++) await new Promise((r) => setTimeout(r, 250));
    if (rid == null) return JSON.stringify({ ok: false, error: "Decky never asked to confirm the install" });
    await B.call("utilities/confirm_plugin_install", rid);
  } finally {
    B.removeEventListener?.("loader/add_plugin_install_prompt", onPrompt);
  }
  await new Promise((r) => setTimeout(r, 8000));
  const doc = window.SteamUIStore?.WindowStore?.GamepadUIMainWindowInstance?.BrowserWindow?.document || document;
  const cancels = [...doc.querySelectorAll("button, div[role=button]")].filter((b) => /^Cancel$/i.test(b.textContent.trim()));
  cancels.forEach((b) => b.click());
  return JSON.stringify({ ok: true, request: String(rid), closedDialogs: cancels.length });
})()
"""


def log(msg: str) -> None:
    print(f"[decky-install] {msg}", flush=True)


def lan_ip_towards(host: str) -> str:
    """This machine's address on the route to the device (no packets sent)."""
    addr = socket.gethostbyname(host.split("@")[-1])
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.connect((addr, 9))
        return s.getsockname()[0]


def plugin_dir_in_zip(zip_path: Path) -> str:
    """The zip's top-level folder, which becomes ~/homebrew/plugins/<dir>."""
    with zipfile.ZipFile(zip_path) as z:
        tops = {n.split("/", 1)[0] for n in z.namelist() if n.strip("/")}
    if len(tops) != 1:
        raise SystemExit(f"expected one top-level folder in {zip_path}, found {sorted(tops)}")
    return tops.pop()


class _QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args, **kwargs) -> None:  # noqa: D401 - silence per-request lines
        pass


def serve(directory: Path, port: int) -> http.server.ThreadingHTTPServer:
    handler = functools.partial(_QuietHandler, directory=str(directory))
    server = http.server.ThreadingHTTPServer(("0.0.0.0", port), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def open_tunnel(host: str, local_port: int) -> subprocess.Popen:
    proc = subprocess.Popen(
        ["ssh", "-o", "ConnectTimeout=10", "-o", "ExitOnForwardFailure=yes", "-N",
         "-L", f"{local_port}:localhost:{DEBUGGER_PORT_ON_DEVICE}", host],
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
    )
    deadline = time.time() + 15
    while time.time() < deadline:
        if proc.poll() is not None:
            err = proc.stderr.read().decode() if proc.stderr else ""
            raise SystemExit(f"ssh tunnel to {host} failed: {err.strip()}")
        with socket.socket() as s:
            if s.connect_ex(("127.0.0.1", local_port)) == 0:
                return proc
        time.sleep(0.3)
    proc.terminate()
    raise SystemExit(f"ssh tunnel to {host} didn't open in time")


async def evaluate_install(port: int, js: str) -> dict:
    async with aiohttp.ClientSession() as session:
        async with session.get(f"http://127.0.0.1:{port}/json/list", timeout=aiohttp.ClientTimeout(total=10)) as resp:
            targets = await resp.json(content_type=None)
        target = next((t for t in targets if t.get("title") == "SharedJSContext"), None)
        if not target:
            raise SystemExit("SharedJSContext not found: is Steam running in Game Mode with Decky?")
        async with session.ws_connect(target["webSocketDebuggerUrl"], max_msg_size=0) as ws:
            await ws.send_json({"id": 1, "method": "Runtime.evaluate",
                                "params": {"expression": js, "awaitPromise": True, "returnByValue": True}})
            async for msg in ws:
                data = json.loads(msg.data)
                if data.get("id") != 1:
                    continue
                result = data.get("result", {})
                if "exceptionDetails" in result:
                    raise SystemExit(f"install script failed: {result['exceptionDetails']}")
                return json.loads(result.get("result", {}).get("value") or "{}")
    raise SystemExit("no reply from Steam's debugger")


def installed_commit(host: str, plugin_dir: str) -> str:
    out = subprocess.run(
        ["ssh", "-o", "ConnectTimeout=10", host, f"cat ~/homebrew/plugins/{plugin_dir}/.build-commit 2>/dev/null"],
        capture_output=True, text=True, check=False,
    )
    return out.stdout.strip()


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--zip", type=Path, help="plugin zip to serve and install")
    src.add_argument("--url", help="install this published zip URL instead")
    ap.add_argument("--host", required=True, help="ssh target, e.g. deck@steamdeck")
    ap.add_argument("--name", help="plugin name for Decky (default: plugin.json name)")
    ap.add_argument("--plugin-dir", help="folder under ~/homebrew/plugins (default: the zip's top folder)")
    ap.add_argument("--expect-commit", help="fail unless the installed .build-commit matches")
    ap.add_argument("--serve-port", type=int, default=8765)
    ap.add_argument("--force", action="store_true", help="install even while a game is running")
    args = ap.parse_args()

    name = args.name or json.loads(Path("plugin.json").read_text())["name"]
    server = tmpdir = None
    if args.zip:
        if not args.zip.is_file():
            raise SystemExit(f"no such zip: {args.zip}")
        plugin_dir = args.plugin_dir or plugin_dir_in_zip(args.zip)
        # A unique file name every time: Decky reinstalled the previous build
        # when the URL repeated.
        tmpdir = Path(tempfile.mkdtemp(prefix="decky-install-"))
        served = f"{plugin_dir}-{int(time.time())}.zip"
        shutil.copy(args.zip, tmpdir / served)
        server = serve(tmpdir, args.serve_port)
        url = f"http://{lan_ip_towards(args.host)}:{args.serve_port}/{served}"
    else:
        plugin_dir = args.plugin_dir or args.url.rsplit("/", 1)[-1].split("-dev")[0].removesuffix(".zip")
        url = args.url

    tunnel_port = free_port()
    log(f"installing {name} from {url} on {args.host}")
    tunnel = open_tunnel(args.host, tunnel_port)
    js = INSTALL_JS % {
        "url": json.dumps(url), "name": json.dumps(name), "version": json.dumps("dev"),
        "itype": INSTALL_TYPE_OVERWRITE, "force": "true" if args.force else "false",
    }
    try:
        result: dict = {}
        for attempt in (1, 2):
            try:
                result = asyncio.run(evaluate_install(tunnel_port, js))
                break
            except (aiohttp.ClientError, ConnectionError, asyncio.TimeoutError) as exc:
                # Steam's debugger sometimes resets the connection (seen once on
                # a Deck, 2026-12-11; the retry went through). If the build
                # landed anyway, that's done; otherwise try once more.
                if args.expect_commit and installed_commit(args.host, plugin_dir) == args.expect_commit:
                    result = {"ok": True, "request": "unknown (connection dropped)", "closedDialogs": 0}
                    break
                log(f"connection to Steam's debugger dropped ({exc}); attempt {attempt} of 2")
                if attempt == 2:
                    result = {"ok": False, "error": f"connection to Steam's debugger dropped: {exc}"}
    finally:
        tunnel.terminate()
        if server:
            server.shutdown()
        if tmpdir:
            shutil.rmtree(tmpdir, ignore_errors=True)

    if not result.get("ok"):
        log(f"FAILED: {result.get('error')} {result.get('running', '')}".rstrip())
        return 1
    log(f"Decky installed it (request {result['request']}, closed {result['closedDialogs']} dialog(s))")
    commit = installed_commit(args.host, plugin_dir)
    if args.expect_commit:
        if commit != args.expect_commit:
            log(f"FAILED: installed .build-commit is {commit or '(none)'}, expected {args.expect_commit}")
            return 1
        log(f"verified: {plugin_dir} is at {commit}")
    else:
        log(f"installed .build-commit: {commit or '(none)'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
