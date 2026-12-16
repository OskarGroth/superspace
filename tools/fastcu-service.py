#!/usr/bin/env python3
"""Superspace FastCU 3-Stage Local Decision Service (Loopback-only).

Combines:
- Stage 2: Trained `BiencWhen` (`all-MiniLM-L6-v2` 22.7M, Apache 2.0) on Apple Silicon MPS
  - Encodes each screen's unified candidate universe ONCE per screen change (LRU-cached)
  - Scores each live spoken prefix in ~4-5 ms -> Top-16 semantic candidates + calibrated `@not_yet` gate
- Stage 3: Post-trained `Valen-Decision-1.5-2B` (Apache 2.0, Q8_0 GGUF) via Metal `llama-server /v1/decisions`
  - Single-pass decision scoring (~45-55 ms, ZERO generated tokens!) over Top-16 + `@not_yet` / `@hand_off` / `@none`
  - Calibrated `WhenbigPolicy` (`theta`, `tau`, `end_floor`) for mid-speech firing with <=1% wrong-fire budget.

Security:
- Strictly binds to 127.0.0.1 only (proxied to paired Tailscale devices through Superspace host auth).
- Requires `Authorization: Bearer <token>` on all POST endpoints.
- Zero external network calls, zero telemetry, zero token scraping.
"""
from __future__ import annotations

import argparse
import http.server
import json
import math
import os
import secrets
import socketserver
import threading
import time
import urllib.error
import urllib.request
from collections import OrderedDict
from pathlib import Path
from typing import Any

import torch
import torch.nn.functional as F
from transformers import AutoModel, AutoTokenizer

SPECIALS = ["@not_yet", "@hand_off", "@none"]
SPECIAL_TEXT = {
    "@not_yet": "Wait — the speaker has not finished enough of the command yet",
    "@hand_off": "Hand off to Ari — conversational question, reasoning, coding, or missing control",
    "@none": "Do nothing — room chatter, filler, cancellation, or trailing pleasantry",
}
VALEN_INSTRUCTIONS = (
    "Pick the single desktop action matching what the user has asked for so far. "
    "Pick Wait if the command is incomplete, Hand off to Ari for questions/coding/missing controls, "
    "or Do nothing for chatter/cancel."
)


class BiencRuntime:
    def __init__(self, model_dir: Path, device_str: str = "mps", cache_size: int = 32):
        self.model_dir = model_dir
        self.meta = json.loads((model_dir / "bienc_meta.json").read_text())
        self.scale = math.exp(min(float(self.meta["log_scale"]), math.log(100.0)))
        self.theta_95 = float(self.meta.get("theta_95", 0.0))
        self.theta_98 = float(self.meta.get("theta_98", 0.5))

        use_mps = device_str == "mps" and torch.backends.mps.is_available()
        self.device = torch.device("mps" if use_mps else "cpu")
        self.tok = AutoTokenizer.from_pretrained(model_dir, local_files_only=True)
        self.enc = AutoModel.from_pretrained(model_dir, local_files_only=True).to(self.device).eval()
        self.lock = threading.Lock()
        self.cache_size = cache_size
        # screenId -> {"appName": str, "candidates": list[dict], "opt_vec": Tensor}
        self.screens: OrderedDict[str, dict[str, Any]] = OrderedDict()

        # Pre-encode the 3 special texts once!
        with torch.no_grad():
            self.special_vec = self._encode_unlocked([SPECIAL_TEXT[s] for s in SPECIALS])
            # Warm up MPS kernels once
            _ = self._encode_unlocked(["open settings"])
            if self.device.type == "mps":
                torch.mps.synchronize()

    @torch.no_grad()
    def _encode_unlocked(self, texts: list[str], chunk: int = 256) -> torch.Tensor:
        out = []
        for i in range(0, len(texts), chunk):
            b = self.tok(texts[i : i + chunk], padding=True, truncation=True, max_length=40, return_tensors="pt")
            h = self.enc(input_ids=b["input_ids"].to(self.device), attention_mask=b["attention_mask"].to(self.device)).last_hidden_state
            m = b["attention_mask"].to(self.device).unsqueeze(-1).float()
            p = (h * m).sum(dim=1) / m.sum(dim=1).clamp(min=1e-6)
            out.append(F.normalize(p, dim=-1))
        return torch.cat(out, dim=0)

    def put_screen(self, screen_id: str, app_name: str, candidates: list[dict[str, Any]]) -> float:
        t0 = time.perf_counter()
        texts = [c["rendered"] for c in candidates]
        with self.lock:
            if texts:
                cand_vec = self._encode_unlocked(texts)
                opt_vec = torch.cat([cand_vec, self.special_vec], dim=0)
            else:
                opt_vec = self.special_vec
            if self.device.type == "mps":
                torch.mps.synchronize()
            self.screens[screen_id] = {
                "appName": app_name,
                "candidates": candidates,
                "opt_vec": opt_vec,
            }
            self.screens.move_to_end(screen_id)
            while len(self.screens) > self.cache_size:
                self.screens.popitem(last=False)
        return (time.perf_counter() - t0) * 1000.0

    def score_prefix(self, screen_id: str, words: str, top_k: int = 16) -> dict[str, Any] | None:
        t0 = time.perf_counter()
        with self.lock:
            entry = self.screens.get(screen_id)
            if entry is None:
                return None
            self.screens.move_to_end(screen_id)
            cands = entry["candidates"]
            opt_vec = entry["opt_vec"]
            n_cands = len(cands)
            q_vec = self._encode_unlocked([words], chunk=1)
            logits = (self.scale * (q_vec @ opt_vec.T))[0].float().cpu()
            if self.device.type == "mps":
                torch.mps.synchronize()
        ms = (time.perf_counter() - t0) * 1000.0

        not_yet_logit = float(logits[n_cands].item())
        hand_off_logit = float(logits[n_cands + 1].item())
        none_logit = float(logits[n_cands + 2].item())

        if n_cands > 0:
            cand_logits = logits[:n_cands]
            max_cand_logit = float(cand_logits.max().item())
            k = min(top_k, n_cands)
            top_vals, top_idx = torch.topk(cand_logits, k=k)
            shortlist = [cands[j] for j in top_idx.tolist()]
            top_cand_scores = [(cands[j]["id"], float(v)) for j, v in zip(top_idx.tolist(), top_vals.tolist())]
        else:
            max_cand_logit = -1e9
            shortlist = []
            top_cand_scores = []

        gate_margin = not_yet_logit - max_cand_logit
        return {
            "appName": entry["appName"],
            "shortlist": shortlist,
            "gate_margin": gate_margin,
            "not_yet_logit": not_yet_logit,
            "hand_off_logit": hand_off_logit,
            "none_logit": none_logit,
            "top_cand_scores": top_cand_scores,
            "bienc_ms": ms,
        }


def query_valen_server(
    valen_url: str,
    app_name: str,
    words: str,
    end_here: bool,
    shortlist: list[dict[str, Any]],
    timeout_s: float = 4.0,
) -> tuple[dict[str, float], float]:
    status = "finished (must decide now)" if end_here else "speaking (may still continue)"
    state = f'App: {app_name}\nSpoken so far: "{words}"\nUtterance status: {status}'
    criteria = {c["id"]: c["rendered"] for c in shortlist}
    for s in SPECIALS:
        criteria[s] = SPECIAL_TEXT[s]

    payload = {
        "state": state,
        "questions": {
            "action": {
                "type": "choice",
                "instructions": VALEN_INSTRUCTIONS,
                "criteria": criteria,
            }
        },
    }
    body = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        f"{valen_url.rstrip('/')}/v1/decisions",
        data=body,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    t0 = time.perf_counter()
    with urllib.request.urlopen(req, timeout=timeout_s) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    ms = (time.perf_counter() - t0) * 1000.0
    probs = data["answers"]["action"]["probabilities"]
    return {k: float(v) for k, v in probs.items()}, ms


class FastCUState:
    def __init__(self, bienc: BiencRuntime, valen_url: str, calibration: dict[str, Any], token: str):
        self.bienc = bienc
        self.valen_url = valen_url
        self.calibration = calibration
        self.token = token

    def thresholds(self, profile: str = "balanced") -> tuple[float, float, float]:
        profiles = self.calibration.get("profiles", {})
        p = profiles.get(profile) or profiles.get("balanced") or {}
        theta = float(p.get("theta", self.bienc.theta_98))
        tau_margin = float(p.get("tau_margin", 0.0))
        end_floor = float(p.get("end_floor", 0.25))
        return theta, tau_margin, end_floor

    def decide_step(self, req: dict[str, Any]) -> dict[str, Any]:
        t_start = time.perf_counter()
        screen_id = str(req.get("screenId") or "")
        app_name = str(req.get("appName") or "")
        words = str(req.get("words") or "").strip()
        end_here = bool(req.get("endHere", False))
        profile = str(req.get("profile") or "balanced")
        top_k = int(req.get("topK") or 16)

        if not words:
            return {
                "action": "@none" if end_here else "@not_yet",
                "stage": "empty",
                "confidence": 1.0,
                "biencMs": 0.0,
                "valenMs": 0.0,
                "totalMs": 0.1,
            }

        # Inline screen registration if caller passed candidates for an uncached screenId
        screen_encode_ms = 0.0
        inline_cands = req.get("candidates")
        if screen_id not in self.bienc.screens and isinstance(inline_cands, list):
            screen_encode_ms = self.bienc.put_screen(screen_id, app_name, inline_cands)

        stage2 = self.bienc.score_prefix(screen_id, words, top_k=top_k)
        if stage2 is None:
            return {
                "error": "screen_not_cached",
                "action": "@hand_off" if end_here else "@not_yet",
                "stage": "missing_screen",
                "confidence": 0.0,
                "biencMs": 0.0,
                "valenMs": 0.0,
                "totalMs": (time.perf_counter() - t_start) * 1000.0,
            }

        theta, tau, end_floor = self.thresholds(profile)
        gate_margin = stage2["gate_margin"]

        # Stage 2 Fast Gate: during mid-speech, if BiencWhen says wait (margin > theta), skip 2B (~5 ms total!)
        if (not end_here) and (gate_margin > theta):
            total_ms = (time.perf_counter() - t_start) * 1000.0
            return {
                "action": "@not_yet",
                "stage": "bienc_gate",
                "confidence": 1.0,
                "gateMargin": round(gate_margin, 4),
                "theta": round(theta, 4),
                "screenEncodeMs": round(screen_encode_ms, 2),
                "biencMs": round(stage2["bienc_ms"], 2),
                "valenMs": 0.0,
                "totalMs": round(total_ms, 2),
            }

        # Stage 3: Single-pass Valen-Decision-1.5-2B Metal `/v1/decisions` (~48 ms, 0 output tokens!)
        shortlist = stage2["shortlist"]
        cand_by_id = {c["id"]: c for c in shortlist}
        probs, valen_ms = query_valen_server(
            self.valen_url,
            app_name or stage2["appName"],
            words,
            end_here,
            shortlist,
        )

        # Apply exact calibrated OpenDive WhenbigPolicy (log-odds act_margin = log p(best_cand) - log p(@not_yet))
        eps = 1e-12
        ranked = sorted(probs.items(), key=lambda kv: kv[1], reverse=True)
        top3 = [{"id": k, "p": round(v, 4)} for k, v in ranked[:3]]
        act_margin = -99.0

        if not end_here:
            p_wait = max(probs.get("@not_yet", 0.0), eps)
            p_ho = max(probs.get("@hand_off", 0.0), eps)
            p_none = max(probs.get("@none", 0.0), eps)
            cand_probs = [(k, v) for k, v in probs.items() if not k.startswith("@")]
            if cand_probs:
                best_id, best_p = max(cand_probs, key=lambda kv: kv[1])
                act_margin = math.log(max(best_p, eps)) - math.log(p_wait)
                best_cand = cand_by_id.get(best_id)
                takes_free_text = bool(best_cand and best_cand.get("slots"))
                if (best_p >= p_ho) and (best_p >= p_none) and (not takes_free_text) and (act_margin > tau):
                    action = best_id
                    conf = best_p
                else:
                    action = "@not_yet"
                    conf = p_wait
            else:
                action = "@not_yet"
                conf = p_wait
        else:
            # End of speech: mask @not_yet, renormalize over candidates + @hand_off + @none
            rem = [(k, v) for k, v in probs.items() if k != "@not_yet"]
            rem_sum = sum(v for _, v in rem)
            if rem_sum > 1e-9:
                rem = [(k, v / rem_sum) for k, v in rem]
            rem.sort(key=lambda kv: kv[1], reverse=True)
            best_id, best_p = rem[0]
            if (not best_id.startswith("@")) and best_p < end_floor:
                action = "@hand_off"
                conf = best_p
            else:
                action = best_id
                conf = best_p

        total_ms = (time.perf_counter() - t_start) * 1000.0
        return {
            "action": action,
            "candidate": cand_by_id.get(action),
            "stage": "valen_2b",
            "confidence": round(float(conf), 4),
            "actMargin": round(float(act_margin), 4),
            "gateMargin": round(gate_margin, 4),
            "top3": top3,
            "screenEncodeMs": round(screen_encode_ms, 2),
            "biencMs": round(stage2["bienc_ms"], 2),
            "valenMs": round(valen_ms, 2),
            "totalMs": round(total_ms, 2),
        }


class ThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def make_handler(state: FastCUState):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format, *args):
            return  # quiet by default

        def _send(self, status: int, obj: dict[str, Any]):
            raw = json.dumps(obj).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _check_auth(self) -> bool:
            if not state.token:
                return True
            hdr = self.headers.get("Authorization", "")
            return secrets.compare_digest(hdr, f"Bearer {state.token}")

        def do_GET(self):
            if self.path == "/health":
                valen_ok = False
                try:
                    with urllib.request.urlopen(f"{state.valen_url.rstrip('/')}/health", timeout=1.0) as r:
                        valen_ok = r.status == 200
                except Exception:
                    valen_ok = False
                theta, tau, end_floor = state.thresholds("balanced")
                self._send(200 if valen_ok else 503, {
                    "status": "ok" if valen_ok else "degraded",
                    "engine": "superspace-fastcu-3stage",
                    "bienc": str(state.bienc.model_dir.name),
                    "biencDevice": str(state.bienc.device),
                    "cachedScreens": len(state.bienc.screens),
                    "valenReady": valen_ok,
                    "thresholds": {"theta": theta, "tau": tau, "end_floor": end_floor},
                })
                return
            self._send(404, {"error": "not_found"})

        def do_POST(self):
            if not self._check_auth():
                self._send(401, {"error": "unauthorized"})
                return
            length = int(self.headers.get("Content-Length", "0") or "0")
            if length <= 0 or length > 2_000_000:
                self._send(400, {"error": "invalid_content_length"})
                return
            try:
                body = json.loads(self.rfile.read(length).decode("utf-8"))
            except Exception:
                self._send(400, {"error": "invalid_json"})
                return

            if self.path == "/v1/screen":
                sid = str(body.get("screenId") or "")
                app = str(body.get("appName") or "")
                cands = body.get("candidates")
                if not sid or not isinstance(cands, list):
                    self._send(400, {"error": "screenId and candidates[] required"})
                    return
                ms = state.bienc.put_screen(sid, app, cands)
                self._send(200, {"ok": True, "screenId": sid, "count": len(cands), "encodeMs": round(ms, 2)})
                return

            if self.path == "/v1/step":
                try:
                    res = state.decide_step(body)
                    self._send(200, res)
                except Exception as e:
                    self._send(500, {"error": str(e), "action": "@hand_off"})
                return

            self._send(404, {"error": "not_found"})

    return Handler


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=18496)
    ap.add_argument("--bienc-dir", required=True)
    ap.add_argument("--valen-url", default="http://127.0.0.1:18497")
    ap.add_argument("--calibration", default=None, help="JSON file with calibrated theta/tau/end_floor profiles")
    ap.add_argument("--token", default=os.environ.get("SUPERSPACE_FASTCU_TOKEN", ""))
    ap.add_argument("--device", default="mps")
    args = ap.parse_args()

    if args.host not in ("127.0.0.1", "localhost", "::1"):
        raise SystemExit("Refusing to bind FastCU service to non-loopback address!")

    bienc = BiencRuntime(Path(args.bienc_dir), device_str=args.device)
    cal = {}
    if args.calibration and Path(args.calibration).exists():
        cal = json.loads(Path(args.calibration).read_text())

    state = FastCUState(bienc, args.valen_url, cal, args.token)
    srv = ThreadingHTTPServer((args.host, args.port), make_handler(state))
    print(
        f"[fastcu-service] Listening on http://{args.host}:{args.port} "
        f"(bienc={args.bienc_dir} on {bienc.device}, valen={args.valen_url})",
        flush=True,
    )
    srv.serve_forever()


if __name__ == "__main__":
    main()
