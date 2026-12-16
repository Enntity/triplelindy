#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Comprehensive single-GB10 TripleLindy performance & multi-client UX benchmark.

Measures against a live Glitter + `triplelindy-hub` stack on NVIDIA DGX Spark (GB10):
  1. Resolution sweep (640x416, 896x576, 1024x640, 1280x800) for Q435B Bank 0 + SparkScore Watch
  2. Direct HTTP/1.1 vs Persistent Binary WebSocket Hub single-step wall latency & wire bytes
  3. Multi-client scaling (1, 2, 3, and 4 concurrent Mac clients) measuring per-client p50/p95
     step latency, KV-cache hit %, and smooth-UX admission behavior on 1 GB10.

Zero third-party dependencies (Python 3.10+ stdlib only).
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import hashlib
import json
import os
import socket
import struct
import time
import urllib.request
import zlib
from typing import Any


def make_png_bytes(width: int, height: int, variant: int = 0) -> bytes:
    """Generates a deterministic desktop-like 32-aligned PNG frame."""
    row = bytearray([0])
    accent = (56 + (variant * 29) % 180, 189, 248)
    for x in range(width):
        if x % 128 < 4 or (x + variant * 17) % 256 < 8:
            row.extend(accent)
        else:
            row.extend((22, 26, 38))
    raw = bytes(row) * height

    def chunk(kind: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(kind + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(raw, level=1))
        + chunk(b"IEND", b"")
    )


def _xor_mask(payload: bytes, mask: bytes) -> bytes:
    n = len(payload)
    if n == 0:
        return b""
    full = (mask * ((n // 4) + 1))[:n]
    return (int.from_bytes(payload, "little") ^ int.from_bytes(full, "little")).to_bytes(n, "little")


def pack_binary_frame(seq: int, w: int, h: int, q4_bytes: bytes, watch_bytes: bytes, request_ack: bool = False) -> bytes:
    flags = 0x00 if request_ack else 0x01
    return (
        struct.pack("!BBHHQI", 0x01, flags, w, h, seq, len(q4_bytes))
        + q4_bytes
        + struct.pack("!I", len(watch_bytes))
        + watch_bytes
    )


async def ws_connect(host: str, port: int, path: str = "/ws/dive") -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
    reader, writer = await asyncio.open_connection(host, port, limit=16 * 1024 * 1024)
    sock = writer.get_extra_info("socket")
    if sock is not None:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    key = base64.b64encode(os.urandom(16)).decode("ascii")
    req = (
        f"GET {path} HTTP/1.1\r\n"
        f"Host: {host}:{port}\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\n"
        "Sec-WebSocket-Version: 13\r\n\r\n"
    ).encode("ascii")
    writer.write(req)
    await writer.drain()
    status_line = await reader.readline()
    if b"101" not in status_line:
        raise RuntimeError(f"WS upgrade failed: {status_line!r}")
    while True:
        line = await reader.readline()
        if not line or line in (b"\r\n", b"\n"):
            break
    return reader, writer


async def ws_send(writer: asyncio.StreamWriter, opcode: int, payload: bytes) -> None:
    mask = os.urandom(4)
    n = len(payload)
    if n < 126:
        hdr = bytes([0x80 | opcode, 0x80 | n])
    elif n < 65536:
        hdr = struct.pack("!BBH", 0x80 | opcode, 0x80 | 126, n)
    else:
        hdr = struct.pack("!BBQ", 0x80 | opcode, 0x80 | 127, n)
    masked = _xor_mask(payload, mask)
    writer.write(hdr + mask + masked)
    await writer.drain()


async def ws_recv(reader: asyncio.StreamReader) -> tuple[int, bytes]:
    hdr = await reader.readexactly(2)
    opcode = hdr[0] & 0x0F
    length = hdr[1] & 0x7F
    if length == 126:
        length = struct.unpack("!H", await reader.readexactly(2))[0]
    elif length == 127:
        length = struct.unpack("!Q", await reader.readexactly(8))[0]
    return opcode, await reader.readexactly(length)


TOOLS = [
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
SYS_MSG = {"role": "system", "content": "You are TripleLindy, a real-time macOS computer-use agent. Emit one concise click tool call."}


COMPACT_SYS_MSG = {
    "role": "system",
    "content": (
        "You are TripleLindy, a real-time macOS computer-use agent. "
        "Coordinates are integers 0..1000 (0,0 top-left; 1000,1000 bottom-right). "
        "Reply with EXACTLY ONE compact action line and nothing else:\n"
        "click(x,y) | rclick(x,y) | dclick(x,y) | move(x,y) | drag(x1,y1,x2,y2) | "
        "scroll(x,y,dy) | type(\"text\",enter0or1) | key(\"cmd+l\") | open(\"App\") | "
        "annotate(x,y,\"label\") | wait(ms) | ask(\"question\") | done(\"summary\")"
    ),
}


async def run_ws_client(
    host: str,
    port: int,
    client_idx: int,
    steps: int,
    action_img: bytes,
    watch_img: bytes,
    w: int,
    h: int,
    with_watch: bool,
    compact_protocol: bool = True,
) -> dict[str, Any]:
    reader, writer = await ws_connect(host, port)
    try:
        await ws_send(writer, 0x1, json.dumps({"type": "hello", "client_id": f"bench-{client_idx}"}).encode())
        _, raw = await ws_recv(reader)
        welcome = json.loads(raw.decode())
        if not welcome.get("admitted", False):
            return {"client": client_idx, "admitted": False, "steps": []}

        sys_msg = COMPACT_SYS_MSG if compact_protocol else SYS_MSG
        warm_msg: dict[str, Any] = {
            "type": "warm",
            "req_id": f"w-{client_idx}",
            "model": "qwen4-35b-a3b",
            "messages": [sys_msg],
            "reasoning_effort": "off",
        }
        if not compact_protocol:
            warm_msg["tools"] = TOOLS
        # Warm client's pinned KV bank
        await ws_send(writer, 0x1, json.dumps(warm_msg).encode())
        _, _ = await ws_recv(reader)

        step_results = []
        for s in range(1, steps + 1):
            t0 = time.perf_counter()
            # 1. Push binary frame pipelined (flags=0x01 NO_ACK -> zero RTT wait before `step`!)
            await ws_send(writer, 0x2, pack_binary_frame(s, w, h, action_img, watch_img, request_ack=False))
            t_frame_ms = (time.perf_counter() - t0) * 1000.0

            # 2. Single-RTT coalesced step (watch + streaming q435b)
            chat_cfg: dict[str, Any] = {
                "model": "qwen4-35b-a3b",
                "max_tokens": 32 if compact_protocol else 48,
                "temperature": 0.0,
                "messages": [
                    sys_msg,
                    {"role": "user", "content": f"Goal for client {client_idx}: Open System Settings and click the blue CTA button."},
                    {
                        "role": "user",
                        "content": [
                            {"type": "image_url", "image_url": {"url": "__FRAME__"}},
                            {"type": "text", "text": f"Step {s}. Next action:" if compact_protocol else f"Step {s}. Emit click tool call now."},
                        ],
                    },
                ],
            }
            if not compact_protocol:
                chat_cfg["tools"] = TOOLS
                chat_cfg["tool_choice"] = "required"

            step_msg: dict[str, Any] = {
                "type": "step",
                "req_id": f"c{client_idx}-s{s}",
                "step": s,
                "speed_mode": "turbo",
                "goal_done_threshold": 0.99,
                "chat": chat_cfg,
            }
            if with_watch and s > 1:
                step_msg["watch"] = {
                    "model": "sparkscore-d3",
                    "state": f"User goal: Open System Settings and enable Dark Mode.\nFrontmost app: Safari.\nPrevious action executed: scroll(500, 500, -200)",
                    "questions": {
                        "goal_achieved": {"type": "noul", "instructions": "Is System Settings Dark Mode already enabled?", "criteria": {"true": "Enabled", "false": "Not yet"}},
                        "action_took_effect": {"type": "noul", "instructions": "Did the last action take effect?", "criteria": {"true": "Yes", "false": "No"}},
                        "screen_blocker": {
                            "type": "choice",
                            "instructions": "Is there a blocker?",
                            "criteria": {"none": "None", "modal_dialog": "Modal", "auth_prompt": "Auth"},
                        },
                        "next_route": {
                            "type": "choice",
                            "instructions": "Route",
                            "criteria": {"act_fast": "Fast", "act_careful": "Careful", "done": "Done"},
                        },
                    },
                }

            await ws_send(writer, 0x1, json.dumps(step_msg).encode())
            first_token_ms = 0.0
            sc_engine_ms = 0.0
            meta: dict[str, Any] = {}
            queue_ms = 0.0
            short_circuited = False
            kv_bank = welcome.get("primary_bank", 0)
            while True:
                _, raw_ev = await ws_recv(reader)
                ev = json.loads(raw_ev.decode())
                et = ev.get("type")
                if et == "watch_result":
                    sc_engine_ms = float(ev.get("body", {}).get("timing", {}).get("engine_ms", 0.0))
                elif et == "chat_chunk" and first_token_ms == 0.0:
                    first_token_ms = (time.perf_counter() - t0) * 1000.0
                elif et == "step_done":
                    meta = ev.get("meta", {})
                    queue_ms = float(ev.get("queue_ms", 0.0))
                    kv_bank = int(ev.get("kv_bank", kv_bank))
                    break
                elif et == "step_short_circuit":
                    short_circuited = True
                    queue_ms = float(ev.get("queue_ms", 0.0))
                    break
                elif et in ("error", "cancelled"):
                    break

            wall_ms = (time.perf_counter() - t0) * 1000.0
            tm = meta.get("timing", {})
            usage = meta.get("usage", {})
            pt = int(usage.get("prompt_tokens", 0))
            ct = int(usage.get("prompt_tokens_details", {}).get("cached_tokens", 0))
            step_results.append({
                "step": s,
                "wall_ms": round(wall_ms, 2),
                "frame_send_ms": round(t_frame_ms, 2),
                "ttft_ms": round(first_token_ms, 2),
                "queue_ms": round(queue_ms, 2),
                "short_circuited": short_circuited,
                "kv_bank": kv_bank,
                "vision_ms": round(float(tm.get("vision_ms", 0.0)), 2),
                "prefill_ms": round(float(tm.get("prefill_ms", 0.0)), 2),
                "decode_ms": round(float(tm.get("decode_ms", 0.0)), 2),
                "tok_per_sec": round(float(tm.get("tok_per_sec", 0.0)), 2),
                "dflash2_avg_accept": round(float(tm.get("dflash2_avg_accept", 0.0)), 2),
                "sparkscore_ms": round(sc_engine_ms, 2),
                "prompt_tokens": pt,
                "cached_tokens": ct,
                "completion_tokens": int(usage.get("completion_tokens", 0)),
                "cache_pct": round((ct / pt) * 100.0, 1) if pt > 0 else 0.0,
            })
        return {
            "client": client_idx,
            "admitted": True,
            "primary_bank": welcome.get("primary_bank"),
            "escalation_bank": welcome.get("escalation_bank"),
            "steps": step_results,
        }
    finally:
        writer.close()
        try:
            await writer.wait_closed()
        except Exception:
            pass


async def run_multi_client_sweep(args: argparse.Namespace) -> None:
    action_img = make_png_bytes(args.width, args.height, variant=1)
    watch_img = make_png_bytes(640, 416, variant=1)

    for n_clients in args.clients:
        t0 = time.perf_counter()
        tasks = [
            run_ws_client(
                args.host,
                args.port,
                i,
                args.steps,
                action_img,
                watch_img,
                args.width,
                args.height,
                with_watch=not args.no_watch,
            )
            for i in range(n_clients)
        ]
        results = await asyncio.gather(*tasks)
        elapsed_s = time.perf_counter() - t0

        admitted = [r for r in results if r.get("admitted")]
        rejected = [r for r in results if not r.get("admitted")]
        all_steps = [st for r in admitted for st in r["steps"]]
        walls = sorted(st["wall_ms"] for st in all_steps)
        tps_vals = [st["tok_per_sec"] for st in all_steps if st["tok_per_sec"] > 0]
        cache_vals = [st["cache_pct"] for st in all_steps if st["prompt_tokens"] > 0]
        banks = sorted({r.get("primary_bank") for r in admitted})

        p50 = walls[len(walls) // 2] if walls else 0.0
        p95 = walls[min(len(walls) - 1, int(len(walls) * 0.95))] if walls else 0.0
        mean_tps = sum(tps_vals) / len(tps_vals) if tps_vals else 0.0
        mean_cache = sum(cache_vals) / len(cache_vals) if cache_vals else 0.0
        agg_sps = len(all_steps) / max(0.001, elapsed_s)

        print(
            f"[clients={n_clients}] admitted={len(admitted)} rejected={len(rejected)} banks={banks} | "
            f"step p50={p50:.1f} ms p95={p95:.1f} ms | agg={agg_sps:.2f} steps/s | "
            f"q435b={mean_tps:.1f} tok/s | kv_cache={mean_cache:.1f}%"
        )
        if args.json_out:
            with open(args.json_out, "a", encoding="utf-8") as f:
                f.write(json.dumps({
                    "n_clients": n_clients,
                    "admitted": len(admitted),
                    "rejected": len(rejected),
                    "banks": banks,
                    "p50_ms": p50,
                    "p95_ms": p95,
                    "agg_steps_per_sec": round(agg_sps, 3),
                    "mean_tok_per_sec": round(mean_tps, 2),
                    "mean_cache_pct": round(mean_cache, 2),
                    "clients": results,
                }) + "\n")


def main() -> None:
    parser = argparse.ArgumentParser(description="TripleLindy Hub multi-client & latency benchmark")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8792)
    parser.add_argument("--clients", type=int, nargs="+", default=[1, 2, 3, 4])
    parser.add_argument("--steps", type=int, default=3)
    parser.add_argument("--width", type=int, default=1024)
    parser.add_argument("--height", type=int, default=640)
    parser.add_argument("--no-watch", action="store_true")
    parser.add_argument("--json-out", default=None)
    args = parser.parse_args()
    asyncio.run(run_multi_client_sweep(args))


if __name__ == "__main__":
    main()
