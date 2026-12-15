#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Live latency & tok/s benchmark for TripleLindy against Glitter (`sparkscore` + `q435b`).

Measures the exact step budget that determines whether an open-source model feels like Skydive:
  1. Q435B Bank 0 Slot-0 warm + repeated visual tool-call latency (vision_ms, prefill_ms, decode_ms, tok/s, DFlash2)
  2. SparkScore System-1 vision watch latency (4 questions in 1 forward pass, remember=false)
  3. SparkScore Safety Gate cold vs warm Knowledge Pack latency (3 questions in 1 forward pass)
"""

from __future__ import annotations

import argparse
import base64
import json
import struct
import time
import urllib.request
import zlib
from typing import Any


def make_synthetic_png_data_url(width: int = 1280, height: int = 768) -> str:
    """Builds a valid 32-aligned synthetic desktop-like PNG without third-party dependencies."""
    row = bytearray([0])  # PNG filter type 0
    for x in range(width):
        row.extend((28, 34, 48) if x % 64 < 60 else (56, 189, 248))
    raw = bytes(row) * height

    def chunk(kind: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(kind + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(raw, level=1))
        + chunk(b"IEND", b"")
    )
    return "data:image/png;base64," + base64.b64encode(png).decode("ascii")


def post_json(url: str, payload: dict[str, Any]) -> tuple[dict[str, Any], float]:
    t0 = time.perf_counter()
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json", "x-lloom-request-class": "foreground"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=60) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    return data, (time.perf_counter() - t0) * 1000.0


def main() -> None:
    parser = argparse.ArgumentParser(description="Benchmark TripleLindy step budget on Glitter")
    parser.add_argument("--url", default="http://127.0.0.1:8791", help="Unified Glitter URL")
    parser.add_argument("--sparkscore-url", default=None, help="Optional separate SparkScore URL")
    parser.add_argument("--runs", type=int, default=3)
    args = parser.parse_args()

    q4_base = args.url.rstrip("/")
    sc_base = (args.sparkscore_url or args.url).rstrip("/")
    frame_url = make_synthetic_png_data_url(1280, 768)

    tools = [
        {
            "type": "function",
            "function": {
                "name": "click",
                "description": "Click normalized 0..1000 coordinates",
                "parameters": {
                    "type": "object",
                    "properties": {"x": {"type": "integer"}, "y": {"type": "integer"}, "label": {"type": "string"}},
                    "required": ["x", "y"],
                },
            },
        }
    ]
    sys_msg = {"role": "system", "content": "You are TripleLindy, a fast macOS desktop agent. Emit one tool call."}

    print(f"Benchmarking TripleLindy against Q435B={q4_base} SparkScore={sc_base} (n={args.runs})")

    # 1. Warm Q435B Bank 0
    warm_out, warm_ms = post_json(
        f"{q4_base}/v1/chat/warm",
        {"model": "qwen4-35b-a3b", "messages": [sys_msg], "tools": tools, "reasoning_effort": "off", "kv_bank": 0},
    )
    print(f"  [warm] Bank 0 Slot 0: wall={warm_ms:.1f} ms")

    # 2. Q435B visual action turns
    q4_walls, q4_tps = [], []
    for r in range(args.runs):
        out, ms = post_json(
            f"{q4_base}/v1/chat/completions",
            {
                "model": "qwen4-35b-a3b",
                "reasoning_effort": "off",
                "skip_thinking": True,
                "kv_bank": 0,
                "max_tokens": 64,
                "temperature": 0.0,
                "tools": tools,
                "tool_choice": "required",
                "messages": [
                    sys_msg,
                    {"role": "user", "content": "Goal: Click the center of the screen."},
                    {
                        "role": "user",
                        "content": [
                            {"type": "image_url", "image_url": {"url": frame_url}},
                            {"type": "text", "text": f"Step {r + 1}. Click the center now."},
                        ],
                    },
                ],
            },
        )
        tm = out.get("timing", {})
        cached = out.get("usage", {}).get("prompt_tokens_details", {}).get("cached_tokens", 0)
        q4_walls.append(ms)
        if tm.get("tok_per_sec"):
            q4_tps.append(float(tm["tok_per_sec"]))
        print(
            f"  [q435b run {r + 1}] wall={ms:.1f} ms | vision={tm.get('vision_ms', 0):.1f} ms | "
            f"prefill={tm.get('prefill_ms', 0):.1f} ms | decode={tm.get('decode_ms', 0):.1f} ms | "
            f"tok/s={tm.get('tok_per_sec', 0):.1f} | cached={cached}"
        )

    # 3. SparkScore vision watch (remember=false)
    watch_walls = []
    for r in range(args.runs):
        out, ms = post_json(
            f"{sc_base}/v1/systemone",
            {
                "model": "sparkscore-d3",
                "state": "User goal: Click the center of the screen.",
                "images": [frame_url],
                "remember": False,
                "questions": {
                    "goal_achieved": {"type": "noul", "instructions": "Is the goal complete?"},
                    "next_route": {
                        "type": "choice",
                        "instructions": "Choose route",
                        "criteria": {"act_fast": "Fast reflex", "act_careful": "Careful", "done": "Done"},
                    },
                },
            },
        )
        watch_walls.append(ms)
        eng = out.get("timing", {}).get("engine_ms", 0)
        print(f"  [sparkscore watch {r + 1}] wall={ms:.1f} ms | engine={eng:.1f} ms")

    # 4. SparkScore safety Knowledge Pack (cold then warm)
    policy = "Safe: clicking navigation. Destructive: deleting files, sending emails, paying."
    for r in range(2):
        out, ms = post_json(
            f"{sc_base}/v1/systemone",
            {
                "model": "sparkscore-d3",
                "knowledge": policy,
                "state": "Proposed action: Click \"Search\" (500, 100).",
                "questions": {
                    "needs_confirm": {"type": "noul", "instructions": "Require confirmation?"},
                },
            },
        )
        print(
            f"  [sparkscore gate {r + 1}] wall={ms:.1f} ms | engine={out.get('timing', {}).get('engine_ms', 0):.1f} ms | "
            f"pack={out.get('pack', 'n/a')}"
        )

    avg_q4 = sum(q4_walls) / max(1, len(q4_walls))
    avg_sc = sum(watch_walls) / max(1, len(watch_walls))
    avg_tps = sum(q4_tps) / max(1, len(q4_tps)) if q4_tps else 0.0
    print(
        f"\nEstimated full step budget (watch + q435b Bank 0): {avg_q4 + avg_sc:.1f} ms/step "
        f"({1000.0 / max(1.0, avg_q4 + avg_sc):.2f} actions/sec, mean q435b={avg_tps:.1f} tok/s)"
    )


if __name__ == "__main__":
    main()
