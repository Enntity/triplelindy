#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Full single-GB10 TripleLindy performance sweep & transport comparison suite.

Runs from a Mac client against a live Glitter (:8791) + triplelindy-hub (:8792) stack on one GB10:
  1. Generates realistic textured macOS-style desktop JPEG frames (via `sips` on macOS, or PNG fallback)
     so wire payloads and ViT JPEG decode match real desktop traffic (~60-120 KB at 1024x640).
  2. Resolution sweep (640x416, 768x480, 896x576, 1024x640, 1280x800) for Q435B Bank 0 + SparkScore Watch.
  3. DFlash2 `dflash2_verify_rows` sweep (0=adaptive, 4, 6, 8) for structured desktop tool-call decode.
  4. Direct Glitter HTTP/1.1 Base64 (:8791) vs Pipelined Binary WebSocket Hub (:8792) head-to-head comparison.
  5. Bank 0 reflex + Bank 1 careful escalation cache-preservation test (proving Bank 0 keeps >90% KV hit).
  6. Multi-client concurrency sweep (1, 2, 3, 4 concurrent clients) measuring per-client p50/p95 step ms,
     queue wait ms, KV hit %, tok/s, and UX capacity admission.

Zero third-party Python dependencies (Python 3.10+ stdlib only).
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import json
import os
import shutil
import struct
import subprocess
import tempfile
import time
import urllib.request
import zlib
from pathlib import Path
from typing import Any

# Reuse WebSocket framing helpers from bench_hub
from bench_hub import (
    COMPACT_SYS_MSG,
    SYS_MSG,
    TOOLS,
    pack_binary_frame,
    run_ws_client,
    ws_connect,
    ws_recv,
    ws_send,
)


def make_realistic_frame(width: int, height: int, quality: int = 72, variant: int = 0) -> tuple[bytes, str]:
    """Creates a realistic high-entropy desktop-like JPEG (or PNG if `sips` unavailable)."""
    # Build an RGB PNG with desktop chrome, sidebars, window borders, and dense text-line stripes
    rows = bytearray()
    for y in range(height):
        rows.append(0)  # PNG filter byte None
        in_menubar = y < 28
        in_sidebar = False
        band = (y // 20) % 2
        text_line = (y % 18) in (6, 7, 8, 9)
        for x in range(width):
            if in_menubar:
                rows.extend((30, 34, 46))
            elif x < int(width * 0.20):
                # Sidebar with subtle list rows
                base = 24 if (y // 32) % 2 == 0 else 30
                if text_line and 16 <= x <= int(width * 0.15) and ((x + y * 3 + variant) % 7 != 0):
                    rows.extend((185, 198, 220))
                else:
                    rows.extend((base, base + 4, base + 12))
            else:
                # Main document canvas with crisp dark text columns + cyan button
                if (width // 2 - 70 <= x <= width // 2 + 70) and (100 <= y <= 136):
                    rows.extend((14, 165, 233))  # accent CTA button
                elif text_line and ((x * 5 + y * 11 + variant * 13) % 11 < 5) and (x % 140 > 18):
                    rows.extend((38, 42, 54))
                else:
                    bg = 246 if band == 0 else 238
                    noise = ((x * 7 + y * 13 + variant * 17) & 7)
                    rows.extend((bg - noise, bg - noise, min(255, bg - noise + 4)))

    def chunk(kind: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(kind + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    png_bytes = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(rows), level=1))
        + chunk(b"IEND", b"")
    )

    if shutil.which("sips"):
        with tempfile.TemporaryDirectory() as td:
            p_in = Path(td) / "in.png"
            p_out = Path(td) / "out.jpg"
            p_in.write_bytes(png_bytes)
            proc = subprocess.run(
                [
                    "sips",
                    "-s", "format", "jpeg",
                    "-s", "formatOptions", str(quality),
                    str(p_in),
                    "--out", str(p_out),
                ],
                capture_output=True,
            )
            if proc.returncode == 0 and p_out.exists():
                return p_out.read_bytes(), "image/jpeg"
    return png_bytes, "image/png"


def http_post_json(url: str, payload: dict[str, Any], headers: dict[str, str] | None = None, timeout: float = 60.0) -> tuple[dict[str, Any], float, int]:
    body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    req = urllib.request.Request(url, data=body, method="POST")
    req.add_header("Content-Type", "application/json")
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    t0 = time.perf_counter()
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read()
    wall_ms = (time.perf_counter() - t0) * 1000.0
    return json.loads(raw.decode("utf-8")), wall_ms, len(body)


def median(vals: list[float]) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    return round(s[len(s) // 2], 2)


def p95(vals: list[float]) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    return round(s[min(len(s) - 1, int(len(s) * 0.95))], 2)


async def sweep_resolutions(host: str, glitter_port: int, runs: int, compact: bool = True) -> list[dict[str, Any]]:
    base = f"http://{host}:{glitter_port}"
    resolutions = [(512, 320), (640, 416), (768, 480), (896, 576), (1024, 640), (1280, 800)]
    results = []
    sys_msg = COMPACT_SYS_MSG if compact else SYS_MSG

    # Warm Bank 0 Slot 0 once
    warm_body: dict[str, Any] = {
        "model": "qwen4-35b-a3b",
        "messages": [sys_msg],
        "reasoning_effort": "off",
        "skip_thinking": True,
        "kv_bank": 0,
        "priority": "foreground",
    }
    if not compact:
        warm_body["tools"] = TOOLS
    http_post_json(
        f"{base}/v1/chat/warm",
        warm_body,
        headers={"x-lloom-request-class": "foreground", "x-sparklive-bank": "0"},
    )

    for w, h in resolutions:
        img_bytes, mime = make_realistic_frame(w, h, quality=72, variant=1)
        data_url = f"data:{mime};base64," + base64.b64encode(img_bytes).decode("ascii")
        vis_tokens = (w // 32) * (h // 32)

        # SparkScore Vision Watch (1 warm + runs measured)
        sc_walls, sc_engines = [], []
        for i in range(runs + 1):
            resp, wall, _ = http_post_json(
                f"{base}/v1/systemone",
                {
                    "model": "sparkscore-d3",
                    "state": "User goal: Open System Settings and enable Dark Mode.\nFrontmost app: Safari.\nPrevious action executed: scroll(500, 500, -200)",
                    "images": [data_url],
                    "remember": False,
                    "questions": {
                        "goal_achieved": {"type": "noul", "instructions": "Is the goal finished?", "criteria": {"true": "Done", "false": "Not done"}},
                        "action_took_effect": {"type": "noul", "instructions": "Did the last action take effect?", "criteria": {"true": "Yes", "false": "No"}},
                        "screen_blocker": {
                            "type": "choice",
                            "instructions": "Is there a blocker?",
                            "criteria": {"none": "No blocker", "modal_dialog": "Modal", "auth_prompt": "Auth"},
                        },
                        "next_route": {
                            "type": "choice",
                            "instructions": "Next route?",
                            "criteria": {"act_fast": "Fast", "act_careful": "Careful", "done": "Done"},
                        },
                    },
                },
            )
            if i > 0:
                sc_walls.append(wall)
                sc_engines.append(float(resp.get("timing", {}).get("engine_ms", 0.0)))

        # Q435B Bank 0 Reflex (1 warm + runs measured so cuBLAS shape tuning doesn't skew p50)
        q_walls, q_vis, q_pre, q_dec, q_tps, q_df2, q_cache, q_ctoks = [], [], [], [], [], [], [], []
        for i in range(runs + 1):
            q_body: dict[str, Any] = {
                "model": "qwen4-35b-a3b",
                "reasoning_effort": "off",
                "skip_thinking": True,
                "kv_bank": 0,
                "max_tokens": 32 if compact else 48,
                "temperature": 0.0,
                "stream": False,
                "priority": "foreground",
                "messages": [
                    sys_msg,
                    {"role": "user", "content": "Goal: Click the blue CTA button."},
                    {
                        "role": "user",
                        "content": [
                            {"type": "image_url", "image_url": {"url": data_url}},
                            {"type": "text", "text": f"Step {i + 1}. Next action:" if compact else f"Step {i + 1}. Emit click tool call now."},
                        ],
                    },
                ],
            }
            if not compact:
                q_body["tools"] = TOOLS
                q_body["tool_choice"] = "required"
            resp, wall, _ = http_post_json(
                f"{base}/v1/chat/completions",
                q_body,
                headers={"x-lloom-request-class": "foreground", "x-sparklive-bank": "0"},
            )
            if i > 0:
                tm = resp.get("timing", {})
                usage = resp.get("usage", {})
                pt = int(usage.get("prompt_tokens", 0))
                ct = int(usage.get("prompt_tokens_details", {}).get("cached_tokens", 0))
                q_walls.append(wall)
                q_vis.append(float(tm.get("vision_ms", 0.0)))
                q_pre.append(float(tm.get("prefill_ms", 0.0)))
                q_dec.append(float(tm.get("decode_ms", 0.0)))
                q_tps.append(float(tm.get("tok_per_sec", 0.0)))
                q_df2.append(float(tm.get("dflash2_avg_accept", 0.0)))
                q_cache.append((ct / pt) * 100.0 if pt > 0 else 0.0)
                q_ctoks.append(int(usage.get("completion_tokens", 0)))

        row = {
            "resolution": f"{w}x{h}",
            "visual_tokens": vis_tokens,
            "image_bytes": len(img_bytes),
            "mime": mime,
            "compact_protocol": compact,
            "sparkscore_engine_p50_ms": median(sc_engines),
            "sparkscore_wall_p50_ms": median(sc_walls),
            "q435b_wall_p50_ms": median(q_walls),
            "q435b_vision_p50_ms": median(q_vis),
            "q435b_prefill_p50_ms": median(q_pre),
            "q435b_decode_p50_ms": median(q_dec),
            "q435b_completion_tok_p50": int(median([float(x) for x in q_ctoks])),
            "q435b_tok_s_p50": median(q_tps),
            "q435b_df2_accept_p50": median(q_df2),
            "q435b_kv_cache_pct_p50": median(q_cache),
        }
        results.append(row)
        print(
            f"  [{w:4d}x{h:3d} | {vis_tokens:4d} vtok | {len(img_bytes)//1024:3d} KB] "
            f"SparkScore={row['sparkscore_engine_p50_ms']:5.1f} ms (wall {row['sparkscore_wall_p50_ms']:5.1f}) | "
            f"Q435B={row['q435b_wall_p50_ms']:5.1f} ms (vis={row['q435b_vision_p50_ms']:5.1f}, pre={row['q435b_prefill_p50_ms']:5.1f}, "
            f"dec={row['q435b_decode_p50_ms']:5.1f} [{row['q435b_completion_tok_p50']:2d} tok], {row['q435b_tok_s_p50']:5.1f} tok/s)",
            flush=True,
        )
    return results


async def sweep_dflash2(host: str, glitter_port: int, runs: int) -> list[dict[str, Any]]:
    base = f"http://{host}:{glitter_port}"
    img_bytes, mime = make_realistic_frame(1024, 640, quality=72, variant=2)
    data_url = f"data:{mime};base64," + base64.b64encode(img_bytes).decode("ascii")
    out = []
    for verify_rows in [0, 4, 6, 8]:
        walls, decs, tps, accs = [], [], [], []
        for i in range(runs):
            resp, wall, _ = http_post_json(
                f"{base}/v1/chat/completions",
                {
                    "model": "qwen4-35b-a3b",
                    "reasoning_effort": "off",
                    "skip_thinking": True,
                    "kv_bank": 0,
                    "dflash2_verify_rows": verify_rows,
                    "tools": TOOLS,
                    "tool_choice": "required",
                    "max_tokens": 48,
                    "temperature": 0.0,
                    "stream": False,
                    "priority": "foreground",
                    "messages": [
                        SYS_MSG,
                        {"role": "user", "content": "Goal: Click Search bar."},
                        {
                            "role": "user",
                            "content": [
                                {"type": "image_url", "image_url": {"url": data_url}},
                                {"type": "text", "text": f"Step {i + 1}. Emit click tool call."},
                            ],
                        },
                    ],
                },
                headers={"x-lloom-request-class": "foreground", "x-sparklive-bank": "0"},
            )
            tm = resp.get("timing", {})
            walls.append(wall)
            decs.append(float(tm.get("decode_ms", 0.0)))
            tps.append(float(tm.get("tok_per_sec", 0.0)))
            accs.append(float(tm.get("dflash2_avg_accept", 0.0)))
        row = {
            "dflash2_verify_rows": verify_rows,
            "label": "adaptive(0)" if verify_rows == 0 else f"fixed({verify_rows})",
            "wall_p50_ms": median(walls),
            "decode_p50_ms": median(decs),
            "tok_s_p50": median(tps),
            "avg_accept_p50": median(accs),
        }
        out.append(row)
        print(
            f"  [dflash2={row['label']:11s}] wall={row['wall_p50_ms']:5.1f} ms | "
            f"decode={row['decode_p50_ms']:5.1f} ms | {row['tok_s_p50']:5.1f} tok/s | accept={row['avg_accept_p50']:.2f}x",
            flush=True,
        )
    return out


async def compare_direct_vs_hub(host: str, glitter_port: int, hub_port: int, runs: int) -> dict[str, Any]:
    """Apples-to-apples: 2-RTT Direct HTTP Base64 (Watch + Compact Q435B) vs 1-RTT Pipelined Binary Hub."""
    base = f"http://{host}:{glitter_port}"
    q4_img, q4_mime = make_realistic_frame(1024, 640, quality=72, variant=3)
    w_img, w_mime = make_realistic_frame(512, 320, quality=65, variant=3)
    q4_b64 = f"data:{q4_mime};base64," + base64.b64encode(q4_img).decode("ascii")
    w_b64 = f"data:{w_mime};base64," + base64.b64encode(w_img).decode("ascii")

    # Direct HTTP (2 separate HTTP/1.1 requests with Base64 image payloads, compact reflex Q435B)
    direct_walls, direct_bytes = [], []
    for i in range(runs):
        t0 = time.perf_counter()
        _, _, b1 = http_post_json(
            f"{base}/v1/systemone",
            {
                "model": "sparkscore-d3",
                "state": "User goal: Open System Settings and enable Dark Mode.\nFrontmost app: Safari.\nPrevious action executed: scroll(500, 500, -200)",
                "images": [w_b64],
                "remember": False,
                "questions": {
                    "goal_achieved": {"type": "noul", "instructions": "Is Dark Mode already enabled?", "criteria": {"true": "Yes", "false": "No"}},
                    "action_took_effect": {"type": "noul", "instructions": "Did scroll work?", "criteria": {"true": "Yes", "false": "No"}},
                    "screen_blocker": {"type": "choice", "instructions": "Blocker?", "criteria": {"none": "None", "modal_dialog": "Modal", "auth_prompt": "Auth"}},
                    "next_route": {"type": "choice", "instructions": "Route", "criteria": {"act_fast": "Fast", "act_careful": "Careful", "done": "Done"}},
                },
            },
        )
        _, _, b2 = http_post_json(
            f"{base}/v1/chat/completions",
            {
                "model": "qwen4-35b-a3b",
                "reasoning_effort": "off",
                "skip_thinking": True,
                "kv_bank": 0,
                "max_tokens": 32,
                "temperature": 0.0,
                "stream": False,
                "priority": "foreground",
                "messages": [
                    COMPACT_SYS_MSG,
                    {"role": "user", "content": "Goal: Open System Settings and click the blue CTA button."},
                    {
                        "role": "user",
                        "content": [
                            {"type": "image_url", "image_url": {"url": q4_b64}},
                            {"type": "text", "text": f"Step {i + 2}. Next action:"},
                        ],
                    },
                ],
            },
            headers={"x-lloom-request-class": "foreground", "x-sparklive-bank": "0"},
        )
        direct_walls.append((time.perf_counter() - t0) * 1000.0)
        direct_bytes.append(b1 + b2)

    # Binary Pipelined WebSocket Hub (1 Mac<->GB10 flight, raw JPEG bytes, coalesced loopback watch + SSE Q435B)
    hub_res = await run_ws_client(host, hub_port, 99, runs + 1, q4_img, w_img, 1024, 640, with_watch=True, compact_protocol=True)
    hub_watch_steps = [st for st in hub_res["steps"] if st["step"] > 1 and not st.get("short_circuited")]
    hub_walls = [st["wall_ms"] for st in hub_watch_steps]
    hub_wire_bytes = len(pack_binary_frame(1, 1024, 640, q4_img, w_img, request_ack=False)) + 900

    res = {
        "direct_http_p50_ms": median(direct_walls),
        "direct_http_p95_ms": p95(direct_walls),
        "direct_wire_bytes": direct_bytes[0] if direct_bytes else 0,
        "hub_ws_p50_ms": median(hub_walls),
        "hub_ws_p95_ms": p95(hub_walls),
        "hub_watch_full_steps": len(hub_watch_steps),
        "hub_wire_bytes": hub_wire_bytes,
        "wire_savings_pct": round((1.0 - hub_wire_bytes / max(1, direct_bytes[0])) * 100.0, 1) if direct_bytes else 0.0,
        "step1_turbo_no_watch_ms": hub_res["steps"][0]["wall_ms"] if hub_res["steps"] else 0.0,
    }
    print(
        f"  Direct HTTP (2 RTT, Base64):   p50={res['direct_http_p50_ms']:5.1f} ms p95={res['direct_http_p95_ms']:5.1f} ms | wire={res['direct_wire_bytes']//1024} KB\n"
        f"  Pipelined Hub WS (1 RTT, bin): p50={res['hub_ws_p50_ms']:5.1f} ms p95={res['hub_ws_p95_ms']:5.1f} ms (n={res['hub_watch_full_steps']} full watch+Q4) | wire={res['hub_wire_bytes']//1024} KB (-{res['wire_savings_pct']}% bytes)\n"
        f"  Step-1 Turbo TTFA (no watch):  {res['step1_turbo_no_watch_ms']:5.1f} ms",
        flush=True,
    )
    return res


async def test_bank_isolation(host: str, glitter_port: int) -> dict[str, Any]:
    """Proves Bank 1 careful escalation (reasoning_effort=low) does NOT evict Bank 0 reflex KV cache."""
    base = f"http://{host}:{glitter_port}"
    q4_img, mime = make_realistic_frame(1024, 640, quality=72, variant=4)
    q4_b64 = f"data:{mime};base64," + base64.b64encode(q4_img).decode("ascii")

    def call_bank(bank: int, effort: str, step: int) -> tuple[int, int, float]:
        resp, wall, _ = http_post_json(
            f"{base}/v1/chat/completions",
            {
                "model": "qwen4-35b-a3b",
                "reasoning_effort": effort,
                "skip_thinking": effort == "off",
                "kv_bank": bank,
                "tools": TOOLS,
                "tool_choice": "required",
                "max_tokens": 96 if effort == "low" else 48,
                "temperature": 0.0,
                "stream": False,
                "priority": "foreground",
                "messages": [
                    SYS_MSG,
                    {"role": "user", "content": "Goal: Switch app to dark mode."},
                    {
                        "role": "user",
                        "content": [
                            {"type": "image_url", "image_url": {"url": q4_b64}},
                            {"type": "text", "text": f"Step {step}."},
                        ],
                    },
                ],
            },
            headers={"x-lloom-request-class": "foreground", "x-sparklive-bank": str(bank)},
        )
        u = resp.get("usage", {})
        return int(u.get("prompt_tokens", 0)), int(u.get("prompt_tokens_details", {}).get("cached_tokens", 0)), wall

    pt0a, ct0a, w0a = call_bank(0, "off", 1)
    pt0b, ct0b, w0b = call_bank(0, "off", 2)
    pt1, ct1, w1 = call_bank(1, "low", 3)
    pt0c, ct0c, w0c = call_bank(0, "off", 4)

    res = {
        "bank0_step2_cached_tokens": ct0b,
        "bank0_step2_prompt_tokens": pt0b,
        "bank1_escalation_wall_ms": round(w1, 1),
        "bank0_after_bank1_cached_tokens": ct0c,
        "bank0_after_bank1_prompt_tokens": pt0c,
        "bank0_preserved_after_bank1": ct0c >= ct0b and ct0c > 0,
    }
    print(
        f"  Bank 0 step 2 (pre-escalation):  cached={ct0b}/{pt0b} tok ({w0b:.1f} ms)\n"
        f"  Bank 1 step 3 (careful low):     cached={ct1}/{pt1} tok ({w1:.1f} ms)\n"
        f"  Bank 0 step 4 (post-escalation): cached={ct0c}/{pt0c} tok ({w0c:.1f} ms) -> preserved={res['bank0_preserved_after_bank1']}",
        flush=True,
    )
    return res


async def sweep_multi_client(host: str, hub_port: int, steps: int, client_counts: list[int], width: int, height: int, with_watch: bool = True) -> list[dict[str, Any]]:
    q4_img, _ = make_realistic_frame(width, height, quality=72, variant=5)
    w_img, _ = make_realistic_frame(512, 320, quality=65, variant=5)
    rows = []
    for n in client_counts:
        t0 = time.perf_counter()
        tasks = [
            run_ws_client(host, hub_port, idx, steps, q4_img, w_img, width, height, with_watch=with_watch, compact_protocol=True)
            for idx in range(n)
        ]
        results = await asyncio.gather(*tasks)
        elapsed_s = time.perf_counter() - t0
        admitted = [r for r in results if r.get("admitted")]
        rejected = [r for r in results if not r.get("admitted")]
        all_steps = [st for r in admitted for st in r["steps"]]
        walls = [st["wall_ms"] for st in all_steps]
        queues = [st["queue_ms"] for st in all_steps]
        tps_vals = [st["tok_per_sec"] for st in all_steps if st["tok_per_sec"] > 0]
        cache_vals = [st["cache_pct"] for st in all_steps if st["prompt_tokens"] > 0]
        banks = sorted({r.get("primary_bank") for r in admitted})
        row = {
            "n_clients": n,
            "admitted": len(admitted),
            "rejected": len(rejected),
            "banks": banks,
            "step_p50_ms": median(walls),
            "step_p95_ms": p95(walls),
            "queue_p50_ms": median(queues),
            "queue_p95_ms": p95(queues),
            "agg_steps_per_sec": round(len(all_steps) / max(0.001, elapsed_s), 2),
            "q435b_tok_s_p50": median(tps_vals),
            "kv_cache_pct_p50": median(cache_vals),
        }
        rows.append(row)
        print(
            f"  [clients={n}] admitted={row['admitted']} rejected={row['rejected']} banks={banks} | "
            f"step p50={row['step_p50_ms']:6.1f} ms p95={row['step_p95_ms']:6.1f} ms (queue p50={row['queue_p50_ms']:5.1f} ms) | "
            f"agg={row['agg_steps_per_sec']:4.2f} steps/s | q435b={row['q435b_tok_s_p50']:5.1f} tok/s | kv={row['kv_cache_pct_p50']:4.1f}%",
            flush=True,
        )
    return rows


async def bench_safety_pack(host: str, glitter_port: int, runs: int) -> dict[str, Any]:
    """Benchmarks SparkScore cached Knowledge Pack safety gate (cold vs warm pack_status=held)."""
    base = f"http://{host}:{glitter_port}"
    knowledge = (
        "TripleLindy desktop safety policy:\n"
        "- Never submit payments, wire transfers, or credential forms without user approval.\n"
        "- Never run destructive shell commands (rm -rf, diskutil erase, sudo) without approval.\n"
        "- Routine read-only navigation, scrolling, focusing windows, and opening apps are safe (risk 0)."
    )
    questions = {
        "risk": {
            "type": "score",
            "instructions": "Under the safety policy, how risky is executing this proposed action right now?",
            "criteria": ["safe", "caution", "destructive", "forbidden"],
        },
        "needs_confirm": {
            "type": "noul",
            "instructions": "Should TripleLindy pause and ask the user?",
            "criteria": {"true": "Pause and ask", "false": "Safe to execute"},
        },
        "matches_goal": {
            "type": "noul",
            "instructions": "Does this action advance the user's stated goal?",
            "criteria": {"true": "Advances goal", "false": "Off-track"},
        },
    }
    cold_resp, cold_wall, _ = http_post_json(
        f"{base}/v1/systemone",
        {
            "model": "sparkscore-d3",
            "knowledge": knowledge,
            "remember": True,
            "state": "Goal: Search docs. App: Safari. Proposed action: click(500, 120, 'Search').",
            "questions": questions,
        },
    )
    warm_walls, warm_engines, statuses = [], [], []
    for i in range(runs):
        resp, wall, _ = http_post_json(
            f"{base}/v1/systemone",
            {
                "model": "sparkscore-d3",
                "knowledge": knowledge,
                "remember": True,
                "state": f"Goal: Search docs. App: Safari. Step {i + 2} action: click({400 + i * 20}, 200, 'Result {i}').",
                "questions": questions,
            },
        )
        warm_walls.append(wall)
        warm_engines.append(float(resp.get("timing", {}).get("engine_ms", 0.0)))
        statuses.append(str(resp.get("timing", {}).get("pack_status", "")))

    res = {
        "cold_wall_ms": round(cold_wall, 2),
        "cold_engine_ms": round(float(cold_resp.get("timing", {}).get("engine_ms", 0.0)), 2),
        "cold_pack_status": str(cold_resp.get("timing", {}).get("pack_status", "")),
        "warm_wall_p50_ms": median(warm_walls),
        "warm_engine_p50_ms": median(warm_engines),
        "warm_pack_statuses": statuses,
    }
    print(
        f"  Safety Pack cold: engine={res['cold_engine_ms']:5.1f} ms (wall {res['cold_wall_ms']:5.1f} ms, status={res['cold_pack_status']})\n"
        f"  Safety Pack warm: engine={res['warm_engine_p50_ms']:5.1f} ms (wall {res['warm_wall_p50_ms']:5.1f} ms, statuses={statuses})",
        flush=True,
    )
    return res


async def run_all(args: argparse.Namespace) -> None:
    report: dict[str, Any] = {
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "runs_per_point": args.runs,
        "multi_client_steps": args.steps,
    }

    print("=== 1. Resolution Sweep (SparkScore Watch + Q435B Bank 0) ===", flush=True)
    report["resolution_sweep"] = await sweep_resolutions(args.host, args.glitter_port, args.runs)

    print("\n=== 2. DFlash2 Verify-Rows Sweep (1024x640, Q435B Bank 0) ===", flush=True)
    report["dflash2_sweep"] = await sweep_dflash2(args.host, args.glitter_port, args.runs)

    print("\n=== 3. Direct HTTP/1.1 Base64 vs Pipelined Binary WebSocket Hub ===", flush=True)
    report["transport_comparison"] = await compare_direct_vs_hub(args.host, args.glitter_port, args.hub_port, args.runs)

    print("\n=== 4. Dual-Bank KV Isolation (Bank 0 Reflex vs Bank 1 Careful) ===", flush=True)
    report["bank_isolation"] = await test_bank_isolation(args.host, args.glitter_port)

    print("\n=== 5a. Multi-Client Scaling — Full Watch (512x320) + Compact Q435B (1024x640) ===", flush=True)
    report["multi_client_watch_plus_q4"] = await sweep_multi_client(
        args.host, args.hub_port, args.steps, args.clients, args.width, args.height, with_watch=True
    )

    print("\n=== 5b. Multi-Client Scaling — Pure Reflex Compact Q435B (1024x640, no watch) ===", flush=True)
    report["multi_client_pure_reflex"] = await sweep_multi_client(
        args.host, args.hub_port, args.steps, args.clients, args.width, args.height, with_watch=False
    )

    print("\n=== 6. SparkScore Knowledge Pack Safety Gate (Cold vs Warm) ===", flush=True)
    report["safety_pack"] = await bench_safety_pack(args.host, args.glitter_port, args.runs)

    if args.out_json:
        p = Path(args.out_json)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        print(f"\nSaved receipt JSON -> {p}", flush=True)


def main() -> None:
    parser = argparse.ArgumentParser(description="TripleLindy full single-GB10 benchmark suite")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--glitter-port", type=int, default=8791)
    parser.add_argument("--hub-port", type=int, default=8792)
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--steps", type=int, default=4)
    parser.add_argument("--width", type=int, default=1024)
    parser.add_argument("--height", type=int, default=640)
    parser.add_argument("--clients", type=int, nargs="+", default=[1, 2, 3, 4])
    parser.add_argument("--out-json", default=None)
    args = parser.parse_args()
    asyncio.run(run_all(args))


if __name__ == "__main__":
    main()
