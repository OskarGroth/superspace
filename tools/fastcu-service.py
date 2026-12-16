#!/usr/bin/env python3
"""Superspace FastCU 3-Stage Local Decision + Earlybird-29M Streaming Audio Service (Loopback-only).

Combines all 3 OpenDive stages in one zero-overhead loopback daemon (100% Apache 2.0 / MIT):
- Stage 1: `Earlybird-29M` (MIT, 16.8 MB) predictive streaming STT (~9 ms per 80 ms PCM frame on CPU)
  with screen-aware `NameBias` (biasing multi-token screen controls & installed app names).
- Stage 2: Trained `BiencWhen` (`all-MiniLM-L6-v2` 22.7M, Apache 2.0) on Apple Silicon MPS
  - Encodes each screen's unified candidate universe ONCE per screen change (LRU-cached)
  - Scores each live spoken prefix in ~3–5 ms -> Top-16 semantic candidates + calibrated `@not_yet` gate.
- Stage 3: Post-trained `Valen-Decision-1.5-2B` (Apache 2.0, Q8_0 GGUF) via Metal `llama-server /v1/decisions`
  - Single-pass decision scoring (~45–50 ms, ZERO generated tokens!) over Top-16 + `@not_yet` / `@hand_off` / `@none`
  - Calibrated `WhenbigPolicy` (`theta`, `tau_margin`, `end_floor`) for mid-speech firing with <=1% wrong-fire budget.

Security:
- Strictly binds to 127.0.0.1 only (proxied to paired Tailscale devices through Superspace host auth).
- Requires `Authorization: Bearer <token>` on all POST endpoints.
- Zero external network calls, zero telemetry, zero token scraping.
"""
from __future__ import annotations

import argparse
import base64
import http.server
import json
import math
import os
import re
import secrets
import socketserver
import sys
import threading
import time
import urllib.error
import urllib.request
from collections import OrderedDict
from pathlib import Path
from typing import Any

import numpy as np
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

# Common voice-control words that benefit from clean screen-aware NameBias
CORE_COMMAND_VOCAB = [
    "Safari", "Chrome", "Finder", "Terminal", "Calculator", "Activity Monitor",
    "TextEdit", "Calendar", "Preview", "Cursor", "Spotify", "Linear", "Slack",
    "Preferences", "Settings", "Screenshot", "Mission Control", "Spotlight",
    "Volume", "Brightness", "Previous", "Next tab", "Last tab", "First tab",
    "Close tab", "New tab", "Reload", "Scroll down", "Scroll up", "Zoom in", "Zoom out",
]


class NameBias:
    """Screen-aware token continuation bias for Earlybird-29M (adapted from OpenDive fastcu/live/namebias.py)."""

    def __init__(self, tokenizer, names: list[str], bonus: float = 3.5):
        self.bonus = float(bonus)
        self.next: dict[tuple[int, ...], set[int]] = {}
        self.longest = 0
        seen: set[tuple[int, ...]] = set()
        for raw in names:
            name = " ".join(str(raw).split()).strip()
            if not name or len(name) > 40:
                continue
            for form in (name, name.lower(), name.title()):
                ids = tuple(tokenizer.encode(form, add_special_tokens=False))
                if len(ids) < 2 or ids in seen:
                    continue
                seen.add(ids)
                self.longest = max(self.longest, len(ids))
                for i in range(1, len(ids)):
                    self.next.setdefault(ids[:i], set()).add(ids[i])

    def pick(self, row: torch.Tensor, toks: list[int]) -> int:
        t = int(row.argmax())
        if not self.next or not toks:
            return t
        best = float(row[t])
        max_n = min(len(toks), self.longest - 1)
        for n in range(1, max_n + 1):
            for cand in self.next.get(tuple(toks[-n:]), ()):
                v = float(row[cand]) + self.bonus
                if v > best:
                    t, best = cand, v
        return t


def install_name_bias(stream, bias: NameBias) -> None:
    def decode(cross, max_new):
        s = stream
        prev = s.hyp
        cache = [None] * len(s.dec.layers)
        logp = F.log_softmax(s._dec([s.bos] + prev, 0, cache, cross), dim=-1)
        keep = 0
        while keep < len(prev) and keep < max_new and bias.pick(logp[keep], prev[:keep]) == prev[keep]:
            keep += 1
        toks = prev[:keep]
        probs = [math.exp(logp[i, t]) for i, t in enumerate(toks)]
        cache = [(k[:, :, : keep + 1], v[:, :, : keep + 1]) for k, v in cache]
        row = logp[keep]
        while len(toks) < max_new:
            t = bias.pick(row, toks)
            if t == s.eos:
                break
            toks.append(t)
            probs.append(math.exp(row[t]))
            if len(toks) >= max_new:
                break
            row = F.log_softmax(s._dec([t], len(toks), cache, cross)[-1], dim=-1)
        s.hyp, s.probs = toks, probs
        s.guess_toks, s.guess_probs = [], []
        if s.n_guess and len(toks) < max_new:
            s._guess(cache, cross, len(toks) + 1)

    stream._decode = decode


class EarlybirdRuntime:
    """In-process Earlybird-29M predictive streaming STT manager (MIT, ~9 ms per 80 ms audio chunk on CPU)."""

    def __init__(self, model_dir: Path, threads: int = 2, max_sessions: int = 8):
        self.model_dir = model_dir
        sys.path.insert(0, str(model_dir))
        from earlybird import Earlybird  # type: ignore

        t0 = time.perf_counter()
        self.eb = Earlybird.from_pretrained(str(model_dir), threads=threads)
        self.load_ms = (time.perf_counter() - t0) * 1000.0
        self.lock = threading.Lock()
        self.max_sessions = max_sessions
        # sessionId -> {"stream": Stream, "screenId": str, "consumedWords": int, "lastEvalText": str, "lastText": str, "lastWords": list, "lastGuess": list}
        self.sessions: OrderedDict[str, dict[str, Any]] = OrderedDict()

    def _get_or_create_unlocked(self, session_id: str, screen_id: str, bias_names: list[str] | None = None) -> dict[str, Any]:
        sess = self.sessions.get(session_id)
        if sess is None:
            st = self.eb.stream(guess=2)
            if bias_names:
                install_name_bias(st, NameBias(self.eb.tok, CORE_COMMAND_VOCAB + bias_names))
            sess = {
                "stream": st,
                "screenId": screen_id,
                "consumedWords": 0,
                "lastEvalText": "",
                "lastText": "",
                "lastWords": [],
                "lastGuess": [],
            }
            self.sessions[session_id] = sess
        elif screen_id and sess["screenId"] != screen_id:
            sess["screenId"] = screen_id
            if bias_names:
                install_name_bias(sess["stream"], NameBias(self.eb.tok, CORE_COMMAND_VOCAB + bias_names))
        self.sessions.move_to_end(session_id)
        while len(self.sessions) > self.max_sessions:
            self.sessions.popitem(last=False)
        return sess

    def reset_session(self, session_id: str) -> None:
        with self.lock:
            sess = self.sessions.get(session_id)
            if sess is not None:
                sess["stream"].reset()
                sess["consumedWords"] = 0
                sess["lastEvalText"] = ""
                sess["lastText"] = ""
                sess["lastWords"] = []
                sess["lastGuess"] = []

    def advance_consumed(self, session_id: str, total_consumed: int) -> None:
        with self.lock:
            sess = self.sessions.get(session_id)
            if sess is not None:
                sess["consumedWords"] = max(sess["consumedWords"], total_consumed)
                sess["lastEvalText"] = ""

    def feed_pcm16(
        self,
        session_id: str,
        screen_id: str,
        pcm_bytes: bytes,
        end_of_utterance: bool,
        bias_names: list[str] | None = None,
    ) -> dict[str, Any]:
        t0 = time.perf_counter()
        samples = np.frombuffer(pcm_bytes, dtype=np.int16).astype(np.float32) / 32768.0 if pcm_bytes else np.zeros(0, dtype=np.float32)

        with self.lock:
            sess = self._get_or_create_unlocked(session_id, screen_id, bias_names=bias_names)
            st = sess["stream"]
            updates = st.feed(samples) if len(samples) > 0 else []
            if end_of_utterance:
                u = st.finish()
            elif updates:
                u = updates[-1]
            else:
                u = st.update()

            text = u.text.strip()
            words = [(w, round(float(p), 3)) for w, p in u.words]
            guess = [(w, round(float(p), 3)) for w, p in u.guess]
            sess["lastText"] = text
            sess["lastWords"] = words
            sess["lastGuess"] = guess

            consumed = sess["consumedWords"]
            if len(words) < consumed:
                consumed = 0
                sess["consumedWords"] = 0

            rem_words = words[consumed:]
            # Mid-speech stability guard: keep words up to the last reasonably confident word (>= 0.65)
            # so brand-new half-heard 20% hallucinations don't misfire!
            if not end_of_utterance:
                stable_end = len(rem_words)
                while stable_end > 0 and rem_words[stable_end - 1][1] < 0.65:
                    stable_end -= 1
                eval_words = [w for w, _ in rem_words[:stable_end]]
            else:
                eval_words = [w for w, _ in rem_words]

            pending_text = " ".join(eval_words).strip()
            changed = (pending_text != sess["lastEvalText"]) or end_of_utterance
            if pending_text:
                sess["lastEvalText"] = pending_text

            if end_of_utterance:
                st.reset()
                sess["consumedWords"] = 0
                sess["lastEvalText"] = ""

        eb_ms = (time.perf_counter() - t0) * 1000.0
        return {
            "text": text,
            "pendingText": pending_text,
            "words": [{"w": w, "p": p} for w, p in words],
            "guess": " ".join(w for w, _ in guess),
            "totalWords": len(words),
            "consumedWords": consumed,
            "changed": changed,
            "earlybirdMs": round(eb_ms, 2),
        }


_ORDINAL_MAP = {
    "1st": "first",
    "2nd": "second",
    "3rd": "third",
    "4th": "fourth",
    "5th": "fifth",
}


def normalize_spoken_command(raw: str) -> str:
    """Normalizes Apple SpeechAnalyzer punctuation & ordinals ('2nd' -> 'second') for BiencWhen & Valen-2B."""
    s = str(raw or "").strip()
    s = s.rstrip(".?!,;:")
    if not s:
        return ""
    tokens = []
    for tok in s.split():
        low = tok.lower()
        stripped = low.rstrip(".,;:!?")
        if stripped in _ORDINAL_MAP:
            tokens.append(_ORDINAL_MAP[stripped])
        else:
            tokens.append(tok)
    return " ".join(tokens).strip()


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
        self.screens: OrderedDict[str, dict[str, Any]] = OrderedDict()

        with torch.no_grad():
            self.special_vec = self._encode_unlocked([SPECIAL_TEXT[s] for s in SPECIALS])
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
        bias_names = [c["title"] for c in candidates if c.get("kind") in ("element", "app") and c.get("title")][:120]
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
                "biasNames": bias_names,
                "opt_vec": opt_vec,
            }
            self.screens.move_to_end(screen_id)
            while len(self.screens) > self.cache_size:
                self.screens.popitem(last=False)
        return (time.perf_counter() - t0) * 1000.0

    def has_screen(self, screen_id: str) -> bool:
        with self.lock:
            return screen_id in self.screens

    def bias_names_for(self, screen_id: str) -> list[str]:
        with self.lock:
            entry = self.screens.get(screen_id)
            return list(entry["biasNames"]) if entry else []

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
    timeout_s: float = 3.2,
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
    def __init__(self, bienc: BiencRuntime, valen_url: str, calibration: dict[str, Any], token: str, earlybird: EarlybirdRuntime | None = None, vision_ready: bool = False):
        self.bienc = bienc
        self.valen_url = valen_url
        self.calibration = calibration
        self.token = token
        self.earlybird = earlybird
        self.vision_ready = vision_ready
        self._send_valen_vision_lock = threading.Lock()

    def thresholds(self, profile: str = "balanced") -> tuple[float, float, float]:
        profiles = self.calibration.get("profiles", {})
        p = profiles.get(profile) or profiles.get("balanced") or {}
        theta = float(p.get("theta", self.bienc.theta_98))
        tau_margin = float(p.get("tau_margin", -1.5))
        # Floor at 0.62 so ambiguous/garbled commands NEVER misfire on 40% guesses (real matches score 0.85-1.00!)
        end_floor = max(float(p.get("end_floor", 0.62)), 0.62)
        return theta, tau_margin, end_floor

    def decide_step(self, req: dict[str, Any]) -> dict[str, Any]:
        t_start = time.perf_counter()
        screen_id = str(req.get("screenId") or "")
        app_name = str(req.get("appName") or "")
        words = normalize_spoken_command(str(req.get("words") or ""))
        end_here = bool(req.get("endHere", False))
        profile = str(req.get("profile") or "balanced")
        top_k = max(1, min(32, int(req.get("topK") or 16)))

        if not words:
            return {
                "action": "@none" if end_here else "@not_yet",
                "stage": "empty",
                "confidence": 1.0,
                "biencMs": 0.0,
                "valenMs": 0.0,
                "totalMs": 0.1,
            }

        screen_encode_ms = 0.0
        inline_cands = req.get("candidates")
        if (not self.bienc.has_screen(screen_id)) and isinstance(inline_cands, list):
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

        theta, tau_margin, end_floor = self.thresholds(profile)
        gate_margin = stage2["gate_margin"]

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

        shortlist = stage2["shortlist"]
        cand_by_id = {c["id"]: c for c in shortlist}
        probs, valen_ms = query_valen_server(
            self.valen_url,
            app_name or stage2["appName"],
            words,
            end_here,
            shortlist,
        )

        eps = 1e-12
        ranked = sorted(probs.items(), key=lambda kv: kv[1], reverse=True)
        top3 = [{"id": k, "p": round(v, 4)} for k, v in ranked[:3]]
        act_margin = -99.0

        if not end_here:
            p_wait = max(probs.get("@not_yet", 0.0), eps)
            p_ho = max(probs.get("@hand_off", 0.0), eps)
            p_none = max(probs.get("@none", 0.0), eps)
            cand_probs = sorted([(k, v) for k, v in probs.items() if not k.startswith("@")], key=lambda kv: kv[1], reverse=True)
            if cand_probs:
                best_id, best_p = cand_probs[0]
                second_p = cand_probs[1][1] if len(cand_probs) > 1 else 0.0
                act_margin = math.log(max(best_p, eps)) - math.log(p_wait)
                best_cand = cand_by_id.get(best_id)
                takes_free_text = bool(best_cand and best_cand.get("slots"))
                # Require genuine confidence (>= 18% absolute, >= 4x runner-up, and log-odds margin > -1.8)
                # so noisy 0.3% mid-speech candidates NEVER misfire!
                min_margin = max(tau_margin, -1.8)
                if (
                    (best_p >= 0.18)
                    and (best_p >= 4.0 * second_p)
                    and (best_p >= p_ho)
                    and (best_p >= p_none)
                    and (not takes_free_text)
                    and (act_margin > min_margin)
                ):
                    action = best_id
                    conf = best_p
                else:
                    action = "@not_yet"
                    conf = p_wait
            else:
                action = "@not_yet"
                conf = p_wait
        else:
            p_wait_raw = probs.get("@not_yet", 0.0)
            rem = [(k, v) for k, v in probs.items() if k != "@not_yet"]
            rem_sum = sum(v for _, v in rem)
            if rem_sum > 1e-9:
                rem = [(k, v / rem_sum) for k, v in rem]
            rem.sort(key=lambda kv: kv[1], reverse=True)
            best_id, best_p = rem[0]
            raw_best_p = probs.get(best_id, 0.0)
            # Only allow split-mass resolution when the two actions are explicitly equivalent intents
            # (e.g. menu:Safari > Settings + sys:app_settings, NEVER distinct actions like Cut vs Copy!).
            second_id, second_p = rem[1] if len(rem) > 1 else ("@none", 0.0)
            def _are_equivalent_actions(a: str, b: str) -> bool:
                pair = {a, b}
                equiv_rules = [
                    ("sys:app_settings", ("settings", "preferences")),
                    ("sys:minimize", ("minimize",)),
                    ("sys:close_window", ("close window", "close")),
                    ("sys:fullscreen", ("full screen", "fullscreen")),
                    ("sys:hide_app", ("hide ",)),
                ]
                for sys_id, needles in equiv_rules:
                    if sys_id in pair:
                        other = (pair - {sys_id}).pop().lower()
                        if other.startswith("menu:") and any(n in other for n in needles):
                            return True
                return False

            split_action_ok = (
                (not best_id.startswith("@"))
                and (not second_id.startswith("@"))
                and best_p >= 0.42
                and (best_p + second_p) >= 0.80
                and _are_equivalent_actions(best_id, second_id)
            )
            # Never inflate a tiny raw guess when Valen put >85% mass on @not_yet!
            if (not best_id.startswith("@")) and (
                (best_p < end_floor and not split_action_ok)
                or (p_wait_raw > 0.85 and raw_best_p < 0.12)
            ):
                action = "@hand_off"
                conf = best_p
            else:
                action = best_id
                conf = best_p

        total_ms = (time.perf_counter() - t_start) * 1000.0
        top1_s = f"{top3[0]['id']}:{top3[0]['p']:.2f}" if top3 else "-"
        if os.environ.get("SUPERSPACE_FASTCU_DEBUG") == "1":
            print(
                f"[pilot-step] end={end_here} app={app_name!r} words={words!r} -> {action} "
                f"(p={conf:.2f}, top1={top1_s}, bienc={stage2['bienc_ms']:.1f}ms, valen={valen_ms:.1f}ms)",
                flush=True,
            )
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

    def handle_vision_grounding(self, req: dict[str, Any]) -> dict[str, Any]:
        """Single-pass Valen-Decision-1.5-2B Vision bbox + presence grounding (0 generated tokens!)."""
        t0 = time.perf_counter()
        if not self.vision_ready:
            return {"ok": False, "found": False, "error": "vision_not_loaded"}
        img_b64 = str(req.get("imageBase64") or "").strip()
        instruction = str(req.get("instruction") or "").strip()
        app_name = str(req.get("appName") or "").strip()
        if not img_b64 or len(img_b64) > 1_400_000 or not instruction:
            return {"ok": False, "found": False, "error": "invalid_vision_request"}

        target_desc = f"{instruction} in {app_name}" if app_name else instruction
        payload = {
            "state": {
                "messages": [
                    {
                        "role": "user",
                        "content": [
                            {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{img_b64}"}}
                        ],
                    }
                ]
            },
            "questions": {
                "target": {"type": "bbox", "instructions": target_desc, "image": 0},
                "present": {
                    "type": "noul",
                    "instructions": f"The UI element or visual item '{instruction}' is clearly visible in this window.",
                },
            },
        }
        body_bytes = json.dumps(payload).encode("utf-8")
        http_req = urllib.request.Request(
            f"{self.valen_url.rstrip('/')}/v1/systemone",
            data=body_bytes,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with self._send_valen_vision_lock:
            with urllib.request.urlopen(http_req, timeout=4.2) as resp:
                raw = json.loads(resp.read().decode("utf-8"))
        valen_ms = (time.perf_counter() - t0) * 1000.0

        answers = raw.get("answers") or raw.get("results") or raw
        t_ans = answers.get("target") if isinstance(answers, dict) else None
        p_ans = answers.get("present") if isinstance(answers, dict) else None
        if not isinstance(t_ans, dict):
            return {"ok": True, "found": False, "valenMs": round(valen_ms, 2)}

        pt = t_ans.get("point")
        bbox = t_ans.get("bbox")
        conf = float(t_ans.get("confidence", 0.0) or 0.0)
        present_prob = 1.0
        if isinstance(p_ans, dict):
            if "probability" in p_ans:
                present_prob = float(p_ans["probability"])
            elif "score" in p_ans:
                present_prob = float(p_ans["score"])
            elif "probabilities" in p_ans and isinstance(p_ans["probabilities"], dict):
                present_prob = float(p_ans["probabilities"].get("true", p_ans["probabilities"].get("yes", 1.0)))

        if isinstance(pt, list) and len(pt) == 2:
            x, y = float(pt[0]), float(pt[1])
        elif isinstance(bbox, list) and len(bbox) == 4:
            x = 0.5 * (float(bbox[0]) + float(bbox[2]))
            y = 0.5 * (float(bbox[1]) + float(bbox[3]))
        else:
            return {"ok": True, "found": False, "valenMs": round(valen_ms, 2)}

        x = max(0.0, min(1.0, x))
        y = max(0.0, min(1.0, y))
        found = bool(conf > 0.0 and present_prob > 0.0)
        if os.environ.get("SUPERSPACE_FASTCU_DEBUG") == "1":
            print(
                f"[pilot-vision] app={app_name!r} target={instruction!r} -> found={found} pt=({x:.3f},{y:.3f}) "
                f"conf={conf:.2f} present={present_prob:.2f} valen={valen_ms:.1f}ms",
                flush=True,
            )
        return {
            "ok": True,
            "found": found,
            "x": round(x, 4),
            "y": round(y, 4),
            "bbox": [round(float(v), 4) for v in bbox] if isinstance(bbox, list) and len(bbox) == 4 else None,
            "confidence": round(conf, 4),
            "presentProb": round(present_prob, 4),
            "valenMs": round(valen_ms, 2),
        }

    def handle_audio_chunk(self, req: dict[str, Any]) -> dict[str, Any]:
        """Dedicated Desktop Pilot Mode endpoint: 80ms PCM16 -> Earlybird-29M -> BiencWhen -> Valen-2B in 1 hop!"""
        t_start = time.perf_counter()
        if self.earlybird is None:
            return {"error": "earlybird_not_loaded", "action": "@not_yet"}

        session_id = str(req.get("sessionId") or "default")
        screen_id = str(req.get("screenId") or "")
        app_name = str(req.get("appName") or "")
        end_here = bool(req.get("endOfUtterance", False))
        profile = str(req.get("profile") or "balanced")

        if req.get("reset"):
            self.earlybird.reset_session(session_id)
            return {"ok": True, "reset": True, "action": "@not_yet"}

        inline_cands = req.get("candidates")
        if screen_id and (not self.bienc.has_screen(screen_id)) and isinstance(inline_cands, list):
            self.bienc.put_screen(screen_id, app_name, inline_cands)

        pcm_b64 = req.get("pcm16Base64") or ""
        pcm_bytes = base64.b64decode(pcm_b64) if pcm_b64 else b""
        bias_names = self.bienc.bias_names_for(screen_id) if screen_id else []

        eb = self.earlybird.feed_pcm16(
            session_id=session_id,
            screen_id=screen_id,
            pcm_bytes=pcm_bytes,
            end_of_utterance=end_here,
            bias_names=bias_names,
        )

        pending = eb["pendingText"]
        # Skip Stage 2/3 if Earlybird hasn't produced new words (or fewer than 2 words mid-speech)
        if not pending or (not end_here and (not eb["changed"] or len(pending.split()) < 2)):
            return {
                "ok": True,
                "text": eb["text"],
                "pendingText": pending,
                "guess": eb["guess"],
                "words": eb["words"],
                "action": "@none" if (end_here and not pending) else "@not_yet",
                "stage": "earlybird_only",
                "firedMid": False,
                "earlybirdMs": eb["earlybirdMs"],
                "biencMs": 0.0,
                "valenMs": 0.0,
                "totalMs": round((time.perf_counter() - t_start) * 1000.0, 2),
            }

        step_res = self.decide_step({
            "screenId": screen_id,
            "appName": app_name,
            "words": pending,
            "endHere": end_here,
            "profile": profile,
        })

        action = step_res.get("action", "@not_yet")
        fired_mid = (not end_here) and (not action.startswith("@"))
        if fired_mid:
            # Advance consumed cursor so subsequent spoken words ("and go to the last tab") carry cleanly!
            self.earlybird.advance_consumed(session_id, eb["totalWords"])

        if end_here or fired_mid:
            print(
                f"[pilot] sid={session_id} end={end_here} app={app_name!r} text={eb['text']!r} "
                f"pending={pending!r} -> {action} (stage={step_res.get('stage')}, p={step_res.get('confidence', 0):.2f}, "
                f"eb={eb['earlybirdMs']}ms, bienc={step_res.get('biencMs', 0)}ms, valen={step_res.get('valenMs', 0)}ms)",
                flush=True,
            )

        return {
            "ok": True,
            "text": eb["text"],
            "pendingText": pending,
            "guess": eb["guess"],
            "words": eb["words"],
            "action": action,
            "candidate": step_res.get("candidate"),
            "stage": step_res.get("stage", "valen_2b"),
            "firedMid": fired_mid,
            "confidence": step_res.get("confidence", 0.0),
            "top3": step_res.get("top3"),
            "earlybirdMs": eb["earlybirdMs"],
            "biencMs": step_res.get("biencMs", 0.0),
            "valenMs": step_res.get("valenMs", 0.0),
            "totalMs": round((time.perf_counter() - t_start) * 1000.0, 2),
        }


class ThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def make_handler(state: FastCUState):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format, *args):
            return

        def _send(self, status: int, obj: dict[str, Any]):
            raw = json.dumps(obj).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _check_auth(self) -> bool:
            # Fail closed: never allow unauthenticated POST requests!
            if not state.token:
                return False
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
                theta, tau_margin, end_floor = state.thresholds("balanced")
                self._send(200 if valen_ok else 503, {
                    "status": "ok" if valen_ok else "degraded",
                    "engine": "superspace-fastcu-3stage-earlybird",
                    "earlybirdReady": state.earlybird is not None,
                    "bienc": str(state.bienc.model_dir.name),
                    "biencDevice": str(state.bienc.device),
                    "cachedScreens": len(state.bienc.screens),
                    "valenReady": valen_ok,
                    "visionReady": bool(state.vision_ready and valen_ok),
                    "thresholds": {"theta": theta, "tau_margin": tau_margin, "end_floor": end_floor},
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

            if self.path == "/v1/audio":
                try:
                    res = state.handle_audio_chunk(body)
                    self._send(200, res)
                except Exception as e:
                    self._send(500, {"error": str(e), "action": "@not_yet"})
                return

            if self.path == "/v1/vision":
                try:
                    res = state.handle_vision_grounding(body)
                    self._send(200, res)
                except Exception as e:
                    self._send(500, {"ok": False, "found": False, "error": str(e)})
                return

            self._send(404, {"error": "not_found"})

    return Handler


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=18496)
    ap.add_argument("--bienc-dir", required=True)
    ap.add_argument("--earlybird-dir", default=None, help="Optional Earlybird-29M directory for /v1/audio streaming STT")
    ap.add_argument("--valen-url", default="http://127.0.0.1:18497")
    ap.add_argument("--calibration", default=None, help="JSON file with calibrated theta/tau_margin/end_floor profiles")
    ap.add_argument("--vision-ready", action="store_true", help="Valen llama-server loaded with --mmproj vision weights")
    ap.add_argument("--device", default="mps")
    args = ap.parse_args()
    service_token = os.environ.get("SUPERSPACE_FASTCU_TOKEN", "").strip()

    if args.host not in ("127.0.0.1", "localhost", "::1"):
        raise SystemExit("Refusing to bind FastCU service to non-loopback address!")

    bienc = BiencRuntime(Path(args.bienc_dir), device_str=args.device)
    earlybird = None
    if args.earlybird_dir and Path(args.earlybird_dir).exists():
        earlybird = EarlybirdRuntime(Path(args.earlybird_dir), threads=2)
        print(f"[fastcu-service] Loaded Earlybird-29M from {args.earlybird_dir} in {earlybird.load_ms:.0f} ms", flush=True)

    cal = {}
    if args.calibration and Path(args.calibration).exists():
        cal = json.loads(Path(args.calibration).read_text())

    state = FastCUState(bienc, args.valen_url, cal, service_token, earlybird=earlybird, vision_ready=bool(args.vision_ready))
    srv = ThreadingHTTPServer((args.host, args.port), make_handler(state))
    print(
        f"[fastcu-service] Listening on http://{args.host}:{args.port} "
        f"(earlybird={'on' if earlybird else 'off'}, vision={'on' if args.vision_ready else 'off'}, bienc={args.bienc_dir} on {bienc.device}, valen={args.valen_url})",
        flush=True,
    )
    srv.serve_forever()


if __name__ == "__main__":
    main()
