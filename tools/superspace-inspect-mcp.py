#!/usr/bin/env python3
"""
Superspace Thin MCP Stdio Server Wrapper (zero external dependencies).

Exposes Superspace's headless `--agent-inspect` semantic UI & 2x Display P3 Metal
compositor inspector to any MCP-compatible coding agent (Claude Code, Codex, Antigravity)
over JSON-RPC 2.0 stdio:
  - `superspace_inspect`: render an offscreen 2x Display P3 Retina frame, dump semantic
    HitRegions + live WorkspaceAccessibilityBridge hierarchy, execute ordered scripted
    actions (`step`, `click`, `diagnose_click`, `scroll`, `resize`, `type`, `key`, `theme`),
    optionally return a base64 PNG image block, and assert framebuffer/AX/zero-occlusion invariants.
  - `superspace_diagnose_click`: run Z-order / clip-rect ghost-click occlusion diagnosis on any target ID.

Usage in MCP config:
  {
    "command": "python3",
    "args": ["/path/to/superspace/tools/superspace-inspect-mcp.py"]
  }
"""

from __future__ import annotations

import base64
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
MACOS_PKG = os.path.join(REPO_ROOT, "apps", "macos")
INSPECT_SRC = os.path.join(MACOS_PKG, "Sources", "SuperspaceMetal", "AgentInspectCLI.swift")

VALID_SCENES = [
    "empty", "split", "approval", "surface", "diffs", "settings",
    "palette", "new-session", "constellation", "flow", "menubar", "ambient",
]


def resolve_binary() -> tuple[list[str], int]:
    """Return a compatible SPM-built `superspace` executable, or fall back to `swift run`."""
    src_mtime = os.path.getmtime(INSPECT_SRC) if os.path.isfile(INSPECT_SRC) else 0.0
    candidates = [
        os.path.join(MACOS_PKG, ".build", "debug", "superspace"),
        os.path.join(MACOS_PKG, ".build", "release", "superspace"),
    ]
    compatible = [
        p for p in candidates
        if os.path.isfile(p) and os.access(p, os.X_OK) and os.path.getmtime(p) >= src_mtime
    ]
    if compatible:
        newest = max(compatible, key=os.path.getmtime)
        return [newest], 60
    return ["swift", "run", "--package-path", MACOS_PKG, "superspace"], 180


def _validate_screenshot_destination(raw_path: str, allowed_root: str) -> str | None:
    """Only allow PNG output paths inside `allowed_root` (no arbitrary filesystem writes)."""
    if not isinstance(raw_path, str) or not raw_path.strip():
        return None
    if not raw_path.lower().endswith(".png"):
        return None
    root_real = os.path.realpath(allowed_root)
    candidate_abs = os.path.abspath(os.path.join(root_real, raw_path)) if not os.path.isabs(raw_path) else os.path.abspath(raw_path)
    candidate_real = os.path.realpath(candidate_abs)
    try:
        if os.path.commonpath([root_real, candidate_real]) != root_real:
            return None
    except ValueError:
        return None
    return candidate_real


def _run_in_isolated_group(cmd: list[str], timeout_s: int) -> tuple[int, str, str]:
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        cwd=REPO_ROOT,
        start_new_session=True,
    )
    try:
        stdout, stderr = proc.communicate(timeout=timeout_s)
        return proc.returncode, stdout, stderr
    except BaseException:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            try:
                proc.kill()
            except OSError:
                pass
        try:
            proc.communicate(timeout=5)
        except Exception:
            pass
        raise


def run_inspect(arguments: dict) -> dict:
    cmd, timeout_s = resolve_binary()
    cmd = cmd + ["--agent-inspect"]
    if arguments.get("scene"):
        cmd += ["--scene", str(arguments["scene"])]
    if arguments.get("size"):
        cmd += ["--size", str(arguments["size"])]
    if arguments.get("scale") is not None:
        cmd += ["--scale", str(arguments["scale"])]
    if arguments.get("light"):
        cmd.append("--light")
    if arguments.get("no_ax"):
        cmd.append("--no-ax")

    include_image = bool(arguments.get("include_image"))
    requested_screenshot = arguments.get("screenshot")
    private_tmp_dir = tempfile.mkdtemp(prefix="superspace_inspect_")
    try:
        screenshot_path = None
        if requested_screenshot is not None:
            validated = _validate_screenshot_destination(str(requested_screenshot), tempfile.gettempdir())
            if validated is None:
                return {
                    "content": [{
                        "type": "text",
                        "text": "Rejected 'screenshot' path: destination must be a .png inside the system temporary directory.",
                    }],
                    "isError": True,
                }
            screenshot_path = validated
        elif include_image:
            screenshot_path = os.path.join(private_tmp_dir, "frame.png")

        if screenshot_path:
            cmd += ["--screenshot", screenshot_path]
        if arguments.get("actions"):
            cmd += ["--actions", json.dumps(arguments["actions"])]
        if arguments.get("assert_invariants"):
            cmd.append("--assert-invariants")

        try:
            returncode, raw_stdout, raw_stderr = _run_in_isolated_group(cmd, timeout_s)
        except subprocess.TimeoutExpired:
            return {
                "content": [{"type": "text", "text": f"Superspace inspect timed out after {timeout_s}s."}],
                "isError": True,
            }
        except OSError as exc:
            return {
                "content": [{"type": "text", "text": f"Failed to execute superspace inspect binary: {exc}"}],
                "isError": True,
            }

        stdout = raw_stdout.strip()
        stderr = raw_stderr.strip()
        is_error = returncode != 0

        if stdout:
            try:
                json.loads(stdout)
                text = stdout
            except json.JSONDecodeError:
                text = stdout + (f"\n[stderr]\n{stderr}" if stderr else "")
                is_error = True
        else:
            text = stderr or f"Superspace inspect exited with code {returncode} and empty output."
            is_error = True

        content: list[dict] = [{"type": "text", "text": text}]
        if not is_error and include_image:
            if not screenshot_path or not os.path.isfile(screenshot_path):
                return {
                    "content": [{"type": "text", "text": "Superspace inspect succeeded but did not produce the expected PNG image."}],
                    "isError": True,
                }
            try:
                with open(screenshot_path, "rb") as f:
                    raw = f.read()
                if not raw:
                    raise OSError("PNG output is empty")
                b64 = base64.b64encode(raw).decode("ascii")
                content.append({"type": "image", "data": b64, "mimeType": "image/png"})
            except OSError as exc:
                return {
                    "content": [{"type": "text", "text": f"Failed to read generated PNG screenshot: {exc}"}],
                    "isError": True,
                }

        return {"content": content, "isError": is_error}
    finally:
        shutil.rmtree(private_tmp_dir, ignore_errors=True)


TOOLS = [
    {
        "name": "superspace_inspect",
        "description": (
            "Render a Superspace native Metal scene offscreen at 2x Display P3, inspect its semantic "
            "HitRegion & WorkspaceAccessibilityBridge tree, run deterministic actions "
            "(step/click/diagnose_click/scroll/resize/type/key/theme), and verify framebuffer, AX, "
            "offline isolation, and zero-occlusion invariants."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "scene": {"type": "string", "enum": VALID_SCENES},
                "size": {"type": "string", "description": "Viewport size in pt, e.g. '1360x860'"},
                "scale": {"type": "number", "description": "Backing scale 1.0..3.0 (default 2.0)"},
                "light": {"type": "boolean", "description": "Render in Light Opal theme when true"},
                "no_ax": {"type": "boolean", "description": "Omit AX tree from JSON output for compact responses"},
                "screenshot": {"type": "string", "description": "Optional output PNG path"},
                "include_image": {
                    "type": "boolean",
                    "description": "When true, also returns the 2x Display P3 Retina PNG as an MCP image content block.",
                },
                "actions": {
                    "type": "array",
                    "description": "Ordered scripted interactions to execute before capturing final state.",
                    "items": {
                        "type": "object",
                        "properties": {
                            "op": {
                                "type": "string",
                                "enum": ["step", "click", "diagnose_click", "scroll", "resize", "type", "key", "theme"],
                            },
                            "id": {"type": "string", "description": "Resolved HitRegion ID (for click/diagnose_click)"},
                            "x": {"type": "number", "description": "Fallback point X in pt"},
                            "y": {"type": "number", "description": "Fallback point Y in pt"},
                            "dy": {"type": "number", "description": "Vertical scroll delta in pt (for scroll)"},
                            "target": {"type": "string", "description": "Scroll target: chat/diffs/settings/sidebar/surface/flow"},
                            "frames": {"type": "integer", "description": "Frame count 1..600 (for step)"},
                            "dt": {"type": "number", "description": "Timestep in seconds (for step, default 1/120)"},
                            "width": {"type": "number", "description": "New viewport width in pt (for resize)"},
                            "height": {"type": "number", "description": "New viewport height in pt (for resize)"},
                            "text": {"type": "string", "description": "Text to insert into active editor (for type)"},
                            "key": {"type": "string", "description": "Key name e.g. return/escape/tab/backspace/k/f/n/comma"},
                            "cmd": {"type": "boolean"},
                            "shift": {"type": "boolean"},
                            "option": {"type": "boolean"},
                            "ctrl": {"type": "boolean"},
                            "light": {"type": "boolean", "description": "Target theme for op='theme'"},
                        },
                        "required": ["op"],
                    },
                },
                "assert_invariants": {"type": "boolean"},
            },
        },
    },
    {
        "name": "superspace_diagnose_click",
        "description": (
            "Check whether a target HitRegion ID is reachable or intercepted by a higher-zOrder "
            "or ancestor-clipped layer in Superspace's Metal scene."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "scene": {"type": "string", "enum": VALID_SCENES},
                "target_id": {"type": "string"},
                "size": {"type": "string"},
                "light": {"type": "boolean"},
            },
            "required": ["target_id"],
        },
    },
]


def send(obj: dict) -> None:
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def main() -> None:
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError as exc:
            send({
                "jsonrpc": "2.0",
                "id": None,
                "error": {"code": -32700, "message": f"Parse error: {exc}"},
            })
            continue
        if not isinstance(req, dict):
            continue
        req_id = req.get("id")
        method = req.get("method")
        params = req.get("params") or {}

        if method == "initialize":
            send({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "protocolVersion": "2024-11-05",
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "superspace-inspect", "version": "1.0.0"},
                },
            })
        elif method == "notifications/initialized":
            continue
        elif method == "tools/list":
            send({"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}})
        elif method == "tools/call":
            name = params.get("name")
            args = params.get("arguments") or {}
            if name == "superspace_inspect":
                res = run_inspect(args)
                send({"jsonrpc": "2.0", "id": req_id, "result": res})
            elif name == "superspace_diagnose_click":
                target_id = args.get("target_id")
                res = run_inspect({
                    "scene": args.get("scene") or "split",
                    "size": args.get("size"),
                    "light": bool(args.get("light")),
                    "no_ax": True,
                    "actions": [{"op": "diagnose_click", "id": target_id}],
                })
                send({"jsonrpc": "2.0", "id": req_id, "result": res})
            else:
                send({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": {"code": -32601, "message": f"Unknown tool: {name}"},
                })
        elif req_id is not None:
            send({
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32601, "message": f"Unknown method: {method}"},
            })


if __name__ == "__main__":
    main()
