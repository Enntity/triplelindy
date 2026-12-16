#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Co-located GB10 binary WebSocket hub for TripleLindy (`triplelindy-hub`).

Runs directly alongside Glitter (`127.0.0.1:8791`) on one NVIDIA DGX Spark (GB10 / SM121):
  1. Accepts persistent TCP_NODELAY RFC 6455 WebSocket connections from Mac clients (`/ws/dive`).
  2. Receives raw binary JPEG frames (0% base64 LAN overhead, single upload reused for both
     `sparkscore` and `q435b`, plus speculative live frame updates while the user speaks).
  3. Coalesces Board 1 (`sparkscore` watch) + Board 2/3 (`q435b` streaming SSE) over `<0.2 ms`
     localhost loopback in ONE Mac<->GB10 round-trip per step.
  4. Pins each active Mac client to a dedicated Glitter KV bank (`Bank 0`, `Bank 1`, `Bank 2`)
     with fair round-robin GPU admission and UX-first concurrency caps (zero cross-client
     prefix cache eviction!).

Zero third-party dependencies (Python 3.10+ stdlib `asyncio` only).
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import hashlib
import json
import socket
import struct
import time
from collections import deque
from dataclasses import dataclass, field
from typing import Any

WS_MAGIC_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
FRAME_MAGIC = 0x01
FRAME_FLAG_NO_ACK = 0x01
MAX_WS_PAYLOAD = 24 * 1024 * 1024


@dataclass
class CachedClientFrame:
    seq: int = 0
    width: int = 0
    height: int = 0
    q4_jpeg: bytes = b""
    watch_jpeg: bytes = b""
    received_at: float = 0.0
    _q4_data_url: str | None = None
    _watch_data_url: str | None = None

    @staticmethod
    def _mime_for(raw: bytes) -> str:
        if raw.startswith(b"\x89PNG\r\n\x1a\n"):
            return "image/png"
        if raw.startswith(b"RIFF") and raw[8:12] == b"WEBP":
            return "image/webp"
        return "image/jpeg"

    def q4_data_url(self) -> str:
        if self._q4_data_url is None:
            mime = self._mime_for(self.q4_jpeg)
            self._q4_data_url = f"data:{mime};base64," + base64.b64encode(self.q4_jpeg).decode("ascii")
        return self._q4_data_url

    def watch_data_url(self) -> str:
        if not self.watch_jpeg:
            return self.q4_data_url()
        if self._watch_data_url is None:
            mime = self._mime_for(self.watch_jpeg)
            self._watch_data_url = f"data:{mime};base64," + base64.b64encode(self.watch_jpeg).decode("ascii")
        return self._watch_data_url


@dataclass
class ClientSession:
    client_id: str
    conn_id: int
    primary_bank: int
    escalation_bank: int | None
    admitted: bool
    connected_at: float = field(default_factory=time.monotonic)
    latest_frame: CachedClientFrame = field(default_factory=CachedClientFrame)
    steps_completed: int = 0
    active_cancel_events: dict[str, asyncio.Event] = field(default_factory=dict)


class BankLeasePool:
    """Assigns Glitter's 3 physical Q435B KV banks (0, 1, 2) for zero cross-client cache thrash.

    - 1 client (solo): owns Bank 0 (reflex `off`) + Bank 1 (careful `low`)
    - 2 clients: Client A pins Bank 0, Client B pins Bank 1, Bank 2 shared for escalation
    - 3 clients: Clients A, B, C pin Banks 0, 1, 2 (reflex `off`), no escalation bank
    - >max_clients: rejected cleanly (or overflow-queued if `allow_overflow=True`).
    """

    def __init__(self, max_clients: int = 3, allow_overflow: bool = False) -> None:
        self.max_clients = max(1, min(3, max_clients))
        self.allow_overflow = allow_overflow
        self.bank_owners: dict[int, int] = {}  # bank -> conn_id
        self.sessions: dict[int, ClientSession] = {}

    def acquire(self, conn_id: int, client_id: str) -> ClientSession:
        for bank in range(self.max_clients):
            if bank not in self.bank_owners:
                self.bank_owners[bank] = conn_id
                sess = ClientSession(
                    client_id=client_id,
                    conn_id=conn_id,
                    primary_bank=bank,
                    escalation_bank=None,
                    admitted=True,
                )
                self.sessions[conn_id] = sess
                self._recompute_escalation_banks()
                return sess

        if self.allow_overflow:
            # Round-robin onto Bank 2 for overflow clients
            sess = ClientSession(
                client_id=client_id,
                conn_id=conn_id,
                primary_bank=min(2, self.max_clients - 1),
                escalation_bank=None,
                admitted=True,
            )
            self.sessions[conn_id] = sess
            self._recompute_escalation_banks()
            return sess

        return ClientSession(
            client_id=client_id,
            conn_id=conn_id,
            primary_bank=0,
            escalation_bank=None,
            admitted=False,
        )

    def release(self, conn_id: int) -> None:
        self.sessions.pop(conn_id, None)
        for b in [k for k, v in self.bank_owners.items() if v == conn_id]:
            self.bank_owners.pop(b, None)
        self._recompute_escalation_banks()

    def _recompute_escalation_banks(self) -> None:
        active = len(self.sessions)
        for sess in self.sessions.values():
            if active <= 1:
                sess.escalation_bank = 1 if sess.primary_bank == 0 else 0
            elif active == 2:
                # Bank 2 is unused as a primary bank, so both clients can share it for rare escalations
                sess.escalation_bank = 2
            else:
                # All 3 banks are pinned to active clients; stay in reflex mode to preserve cache hits
                sess.escalation_bank = None


class FairGpuArbiter:
    """Fair FIFO / round-robin GPU admission across concurrent clients on 1 GB10.

    Serializes Glitter GPU calls cleanly in user space so we measure exact queue wait ms,
    avoid thundering-herd retries, and guarantee no single client starves others.
    """

    def __init__(self) -> None:
        self._lock = asyncio.Lock()
        self._queue_depth = 0
        self.current_owner_conn_id: int | None = None
        self.step_latencies_ms: deque[float] = deque(maxlen=128)
        self.q4_tps_samples: deque[float] = deque(maxlen=128)
        self.sc_ms_samples: deque[float] = deque(maxlen=128)

    @property
    def queue_depth(self) -> int:
        return self._queue_depth

    def record_step(self, total_ms: float, tps: float = 0.0, sc_ms: float = 0.0) -> None:
        if total_ms > 0:
            self.step_latencies_ms.append(total_ms)
        if tps > 0:
            self.q4_tps_samples.append(tps)
        if sc_ms > 0:
            self.sc_ms_samples.append(sc_ms)

    def stats(self) -> dict[str, Any]:
        def pct(vals: deque[float], q: float) -> float:
            if not vals:
                return 0.0
            s = sorted(vals)
            idx = min(len(s) - 1, int(len(s) * q))
            return round(s[idx], 2)

        return {
            "queue_depth": self._queue_depth,
            "samples": len(self.step_latencies_ms),
            "step_p50_ms": pct(self.step_latencies_ms, 0.50),
            "step_p95_ms": pct(self.step_latencies_ms, 0.95),
            "q435b_p50_tok_s": pct(self.q4_tps_samples, 0.50),
            "sparkscore_p50_ms": pct(self.sc_ms_samples, 0.50),
        }

    async def acquire_slot(self, conn_id: int, cancel_ev: asyncio.Event | None = None) -> float:
        t0 = time.perf_counter()
        self._queue_depth += 1
        try:
            if cancel_ev is None:
                await self._lock.acquire()
            else:
                acq_task = asyncio.create_task(self._lock.acquire())
                can_task = asyncio.create_task(cancel_ev.wait())
                done, pending = await asyncio.wait(
                    {acq_task, can_task},
                    return_when=asyncio.FIRST_COMPLETED,
                )
                for p in pending:
                    p.cancel()
                if can_task in done and not acq_task.done():
                    raise asyncio.CancelledError("Cancelled while queued for GB10 slot")
                if acq_task.done() and cancel_ev.is_set():
                    self._lock.release()
                    raise asyncio.CancelledError("Cancelled on GB10 slot handoff")
        except BaseException:
            self._queue_depth = max(0, self._queue_depth - 1)
            raise
        self._queue_depth = max(0, self._queue_depth - 1)
        self.current_owner_conn_id = conn_id
        return (time.perf_counter() - t0) * 1000.0

    def release_slot(self, conn_id: int | None = None) -> None:
        if conn_id is None or self.current_owner_conn_id == conn_id:
            self.current_owner_conn_id = None
        if self._lock.locked():
            self._lock.release()


# ── Minimal Zero-Dependency Async HTTP/1.1 Loopback Client to Glitter ────────


async def _open_tcp(host: str, port: int) -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
    reader, writer = await asyncio.open_connection(host, port, limit=16 * 1024 * 1024)
    sock = writer.get_extra_info("socket")
    if sock is not None:
        try:
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError:
            pass
    return reader, writer


async def http_json_call(
    host: str,
    port: int,
    method: str,
    path: str,
    payload: dict[str, Any] | None = None,
    headers: dict[str, str] | None = None,
    cancel_ev: asyncio.Event | None = None,
    timeout: float = 45.0,
) -> tuple[int, dict[str, Any]]:
    body = json.dumps(payload, separators=(",", ":")).encode("utf-8") if payload is not None else b""
    hdr_lines = [
        f"{method} {path} HTTP/1.1",
        f"Host: {host}:{port}",
        "Connection: close",
    ]
    if payload is not None:
        hdr_lines.append("Content-Type: application/json")
        hdr_lines.append(f"Content-Length: {len(body)}")
    for k, v in (headers or {}).items():
        hdr_lines.append(f"{k}: {v}")
    raw_req = ("\r\n".join(hdr_lines) + "\r\n\r\n").encode("utf-8") + body

    reader, writer = await asyncio.wait_for(_open_tcp(host, port), timeout=5.0)
    try:
        writer.write(raw_req)
        await writer.drain()

        read_task = asyncio.create_task(reader.read(-1))
        if cancel_ev is not None:
            can_task = asyncio.create_task(cancel_ev.wait())
            done, pending = await asyncio.wait(
                {read_task, can_task},
                timeout=timeout,
                return_when=asyncio.FIRST_COMPLETED,
            )
            for p in pending:
                p.cancel()
            if not done:
                raise asyncio.TimeoutError(f"Glitter {path} timed out")
            if can_task in done and not read_task.done():
                raise asyncio.CancelledError("Cancelled by client")
            raw_resp = read_task.result()
        else:
            raw_resp = await asyncio.wait_for(read_task, timeout=timeout)
    finally:
        writer.close()
        try:
            await writer.wait_closed()
        except Exception:
            pass

    sep = raw_resp.find(b"\r\n\r\n")
    if sep < 0:
        return 502, {"error": "malformed HTTP response from Glitter"}
    status_line = raw_resp[:sep].split(b"\r\n", 1)[0].decode("latin1", errors="replace")
    parts = status_line.split(" ", 2)
    status = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else 502
    resp_body = raw_resp[sep + 4 :]
    try:
        obj = json.loads(resp_body.decode("utf-8"))
    except Exception:
        obj = {"raw": resp_body.decode("utf-8", errors="replace")}
    return status, obj


async def http_sse_chat(
    host: str,
    port: int,
    payload: dict[str, Any],
    headers: dict[str, str],
    cancel_ev: asyncio.Event,
    on_sse_json: Any,
    timeout: float = 60.0,
) -> tuple[int, dict[str, Any]]:
    body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    hdr_lines = [
        "POST /v1/chat/completions HTTP/1.1",
        f"Host: {host}:{port}",
        "Content-Type: application/json",
        f"Content-Length: {len(body)}",
        "Connection: close",
    ]
    for k, v in headers.items():
        hdr_lines.append(f"{k}: {v}")
    raw_req = ("\r\n".join(hdr_lines) + "\r\n\r\n").encode("utf-8") + body

    reader, writer = await asyncio.wait_for(_open_tcp(host, port), timeout=5.0)
    try:
        writer.write(raw_req)
        await writer.drain()

        status_line = await asyncio.wait_for(reader.readline(), timeout=timeout)
        parts = status_line.decode("latin1", errors="replace").split(" ", 2)
        status = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else 502

        while True:
            hline = await asyncio.wait_for(reader.readline(), timeout=10.0)
            if not hline or hline in (b"\r\n", b"\n"):
                break

        if status != 200:
            err_bytes = await reader.read(-1)
            try:
                return status, json.loads(err_bytes.decode("utf-8"))
            except Exception:
                return status, {"error": err_bytes.decode("utf-8", errors="replace")}

        last_meta: dict[str, Any] = {}
        while not cancel_ev.is_set():
            line_task = asyncio.create_task(reader.readline())
            can_task = asyncio.create_task(cancel_ev.wait())
            done, pending = await asyncio.wait(
                {line_task, can_task},
                timeout=timeout,
                return_when=asyncio.FIRST_COMPLETED,
            )
            for p in pending:
                p.cancel()
            if not done:
                raise asyncio.TimeoutError("Glitter SSE stream stalled")
            if can_task in done and not line_task.done():
                raise asyncio.CancelledError("Cancelled by client")
            raw_line = line_task.result()
            if not raw_line:
                break
            text = raw_line.decode("utf-8", errors="replace").strip()
            if not text.startswith("data:"):
                continue
            chunk_str = text[5:].strip()
            if chunk_str == "[DONE]":
                break
            try:
                obj = json.loads(chunk_str)
            except Exception:
                continue
            if "usage" in obj or "timing" in obj:
                last_meta = obj
            await on_sse_json(obj)
        if cancel_ev.is_set():
            raise asyncio.CancelledError("Cancelled by client")
        return 200, last_meta
    finally:
        # Closing socket immediately trips Glitter's `is_client_disconnected(fd)` check (<= 1 token).
        writer.close()
        try:
            await writer.wait_closed()
        except Exception:
            pass


# ── Minimal RFC 6455 WebSocket Framing (Zero Dependencies) ───────────────────


async def ws_send_frame(writer: asyncio.StreamWriter, opcode: int, payload: bytes) -> None:
    n = len(payload)
    if n < 126:
        hdr = bytes([0x80 | opcode, n])
    elif n < 65536:
        hdr = struct.pack("!BBH", 0x80 | opcode, 126, n)
    else:
        hdr = struct.pack("!BBQ", 0x80 | opcode, 127, n)
    writer.write(hdr + payload)
    await writer.drain()


async def ws_send_json(writer: asyncio.StreamWriter, lock: asyncio.Lock, obj: dict[str, Any]) -> None:
    data = json.dumps(obj, separators=(",", ":")).encode("utf-8")
    async with lock:
        await ws_send_frame(writer, 0x1, data)


def _unmask_ws_bytes(raw: bytes, mask: bytes) -> bytes:
    """Fast C-level XOR unmasking (~300x faster than Python per-byte loops on 100 KB+ JPEGs)."""
    n = len(raw)
    if n == 0:
        return b""
    full_mask = (mask * ((n // 4) + 1))[:n]
    return (int.from_bytes(raw, "little") ^ int.from_bytes(full_mask, "little")).to_bytes(n, "little")


async def ws_read_frame(reader: asyncio.StreamReader) -> tuple[int, bytes] | None:
    """Reads one complete RFC 6455 WebSocket message (reassembling fragmented frames)."""
    msg_opcode: int | None = None
    fragments: list[bytes] = []
    total_len = 0

    while True:
        try:
            hdr = await reader.readexactly(2)
        except asyncio.IncompleteReadError:
            return None
        b0, b1 = hdr[0], hdr[1]
        fin = (b0 & 0x80) != 0
        opcode = b0 & 0x0F
        masked = (b1 & 0x80) != 0
        length = b1 & 0x7F
        if length == 126:
            length = struct.unpack("!H", await reader.readexactly(2))[0]
        elif length == 127:
            length = struct.unpack("!Q", await reader.readexactly(8))[0]
        if length > MAX_WS_PAYLOAD or total_len + length > MAX_WS_PAYLOAD:
            raise ValueError(f"WebSocket payload {total_len + length} exceeds limit")
        mask = await reader.readexactly(4) if masked else b""
        raw = await reader.readexactly(length) if length > 0 else b""
        data = _unmask_ws_bytes(raw, mask) if masked else raw

        # Control frames (Close/Ping/Pong) are never fragmented
        if opcode >= 0x8:
            return opcode, data

        if opcode != 0x0:
            msg_opcode = opcode
        fragments.append(data)
        total_len += len(data)
        if fin:
            final_op = msg_opcode if msg_opcode is not None else opcode
            return final_op, (fragments[0] if len(fragments) == 1 else b"".join(fragments))


def parse_binary_frame(payload: bytes) -> tuple[int, CachedClientFrame]:
    """Binary frame format (`0x01`):
       [1B magic=0x01][1B flags][2B width][2B height][8B frame_seq]
       [4B q4_jpeg_len][q4_jpeg][4B watch_jpeg_len][watch_jpeg]
    """
    if len(payload) < 22 or payload[0] != FRAME_MAGIC:
        raise ValueError("Invalid TripleLindy binary frame header")
    _magic, flags, width, height, seq, q4_len = struct.unpack("!BBHHQI", payload[:18])
    off = 18
    if off + q4_len + 4 > len(payload):
        raise ValueError("Truncated q4_jpeg payload")
    q4_jpeg = payload[off : off + q4_len]
    off += q4_len
    watch_len = struct.unpack("!I", payload[off : off + 4])[0]
    off += 4
    if off + watch_len > len(payload):
        raise ValueError("Truncated watch_jpeg payload")
    watch_jpeg = payload[off : off + watch_len] if watch_len > 0 else b""
    return flags, CachedClientFrame(
        seq=seq,
        width=width,
        height=height,
        q4_jpeg=q4_jpeg,
        watch_jpeg=watch_jpeg,
        received_at=time.monotonic(),
    )


# ── TripleLindy Hub Server ───────────────────────────────────────────────────


class TripleLindyHub:
    def __init__(
        self,
        glitter_host: str,
        glitter_port: int,
        sparkscore_host: str | None = None,
        sparkscore_port: int | None = None,
        max_clients: int = 3,
        allow_overflow: bool = False,
    ) -> None:
        self.glitter_host = glitter_host
        self.glitter_port = glitter_port
        self.sc_host = sparkscore_host or glitter_host
        self.sc_port = sparkscore_port or glitter_port
        self.pool = BankLeasePool(max_clients=max_clients, allow_overflow=allow_overflow)
        self.arbiter = FairGpuArbiter()
        self._next_conn_id = 0

    def _inject_frame_into_messages(self, messages: list[dict[str, Any]], data_url: str) -> list[dict[str, Any]]:
        """Replaces placeholder `__FRAME__` URLs in tail message with the cached binary frame."""
        out: list[dict[str, Any]] = []
        for m in messages:
            content = m.get("content")
            if isinstance(content, list):
                new_parts = []
                for p in content:
                    if isinstance(p, dict) and p.get("type") == "image_url":
                        iu = p.get("image_url")
                        if isinstance(iu, dict) and iu.get("url") == "__FRAME__":
                            new_parts.append({"type": "image_url", "image_url": {"url": data_url}})
                            continue
                    new_parts.append(p)
                m2 = dict(m)
                m2["content"] = new_parts
                out.append(m2)
            else:
                out.append(m)
        return out

    async def handle_connection(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        sock = writer.get_extra_info("socket")
        if sock is not None:
            try:
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            except OSError:
                pass

        try:
            req_line = await asyncio.wait_for(reader.readline(), timeout=10.0)
            if not req_line:
                return
            parts = req_line.decode("latin1", errors="replace").strip().split(" ")
            if len(parts) < 2:
                return
            method, path = parts[0], parts[1].split("?", 1)[0]

            headers: dict[str, str] = {}
            while True:
                line = await asyncio.wait_for(reader.readline(), timeout=10.0)
                if not line or line in (b"\r\n", b"\n"):
                    break
                if b":" in line:
                    k, v = line.decode("latin1", errors="replace").split(":", 1)
                    headers[k.strip().lower()] = v.strip()

            if headers.get("upgrade", "").lower() == "websocket" and path == "/ws/dive":
                await self._handle_ws(reader, writer, headers)
                return

            if method == "GET" and path in ("/health", "/v1/stats"):
                await self._handle_http_health(writer)
                return

            self._write_http_json(writer, 404, {"ok": False, "error": f"unknown route {path}"})
            await writer.drain()
        except Exception:
            pass
        finally:
            writer.close()
            try:
                await writer.wait_closed()
            except Exception:
                pass

    def _write_http_json(self, writer: asyncio.StreamWriter, code: int, obj: dict[str, Any]) -> None:
        body = json.dumps(obj).encode("utf-8")
        reason = "OK" if code == 200 else "Not Found"
        hdr = (
            f"HTTP/1.1 {code} {reason}\r\n"
            f"Content-Type: application/json\r\n"
            f"Content-Length: {len(body)}\r\n"
            f"Connection: close\r\n"
            f"Access-Control-Allow-Origin: *\r\n\r\n"
        ).encode("utf-8")
        writer.write(hdr + body)

    async def _handle_http_health(self, writer: asyncio.StreamWriter) -> None:
        glitter_status, glitter_health = 503, {"ok": False}
        try:
            glitter_status, glitter_health = await http_json_call(
                self.glitter_host, self.glitter_port, "GET", "/health", timeout=4.0
            )
        except Exception as exc:
            glitter_health = {"ok": False, "error": str(exc)}

        payload = {
            "ok": glitter_status == 200,
            "triplelindy_hub": True,
            "hub_version": "0.2.0",
            "ws_path": "/ws/dive",
            "active_clients": len(self.pool.sessions),
            "max_clients": self.pool.max_clients,
            "banks_assigned": {str(b): cid for b, cid in self.pool.bank_owners.items()},
            "metrics": self.arbiter.stats(),
            "device": glitter_health.get("device", ""),
            "capabilities": glitter_health.get("capabilities", {}),
            "weight_arena_gib": glitter_health.get("weight_arena_gib"),
            "mem_avail_gib": glitter_health.get("mem_avail_gib"),
            "loaded_sparkles": glitter_health.get("loaded_sparkles", []),
        }
        self._write_http_json(writer, 200 if glitter_status == 200 else 503, payload)
        await writer.drain()

    async def _handle_ws(
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        headers: dict[str, str],
    ) -> None:
        key = headers.get("sec-websocket-key", "")
        if not key:
            self._write_http_json(writer, 400, {"error": "missing Sec-WebSocket-Key"})
            await writer.drain()
            return
        accept = base64.b64encode(hashlib.sha1((key + WS_MAGIC_GUID).encode("ascii")).digest()).decode("ascii")
        resp = (
            "HTTP/1.1 101 Switching Protocols\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
        ).encode("ascii")
        writer.write(resp)
        await writer.drain()

        self._next_conn_id += 1
        conn_id = self._next_conn_id
        send_lock = asyncio.Lock()
        session: ClientSession | None = None
        running_tasks: set[asyncio.Task[Any]] = set()

        try:
            while True:
                frame = await ws_read_frame(reader)
                if frame is None:
                    break
                opcode, payload = frame
                if opcode == 0x8:  # Close
                    break
                if opcode == 0x9:  # Ping
                    async with send_lock:
                        await ws_send_frame(writer, 0xA, payload)
                    continue
                if opcode == 0x2:  # Binary live frame upload!
                    if session is None or not session.admitted:
                        continue
                    try:
                        flags, cf = parse_binary_frame(payload)
                        session.latest_frame = cf
                        if (flags & FRAME_FLAG_NO_ACK) == 0:
                            await ws_send_json(
                                writer,
                                send_lock,
                                {
                                    "type": "frame_ack",
                                    "seq": cf.seq,
                                    "q4_bytes": len(cf.q4_jpeg),
                                    "watch_bytes": len(cf.watch_jpeg),
                                },
                            )
                    except Exception as exc:
                        await ws_send_json(writer, send_lock, {"type": "error", "error": str(exc)})
                    continue

                if opcode != 0x1:
                    continue

                try:
                    msg = json.loads(payload.decode("utf-8"))
                except Exception:
                    continue
                mtype = msg.get("type", "")

                if mtype == "hello":
                    cid = str(msg.get("client_id") or f"client-{conn_id}")
                    if session is None:
                        session = self.pool.acquire(conn_id, cid)
                    glitter_status, glitter_health = 503, {}
                    try:
                        glitter_status, glitter_health = await http_json_call(
                            self.glitter_host, self.glitter_port, "GET", "/health", timeout=4.0
                        )
                    except Exception:
                        pass
                    await ws_send_json(
                        writer,
                        send_lock,
                        {
                            "type": "welcome",
                            "admitted": session.admitted,
                            "client_id": session.client_id,
                            "primary_bank": session.primary_bank,
                            "escalation_bank": session.escalation_bank,
                            "active_clients": len(self.pool.sessions),
                            "max_clients": self.pool.max_clients,
                            "glitter_ok": glitter_status == 200,
                            "capabilities": glitter_health.get("capabilities", {}),
                            "device": glitter_health.get("device", ""),
                            "weight_arena_gib": glitter_health.get("weight_arena_gib"),
                            "mem_avail_gib": glitter_health.get("mem_avail_gib"),
                            "loaded_sparkles": glitter_health.get("loaded_sparkles", []),
                            "metrics": self.arbiter.stats(),
                        },
                    )
                    continue

                if session is None or not session.admitted:
                    await ws_send_json(
                        writer,
                        send_lock,
                        {
                            "type": "error",
                            "req_id": msg.get("req_id", ""),
                            "code": "AT_UX_CAPACITY",
                            "error": f"GB10 at smooth-UX capacity ({self.pool.max_clients} active clients)",
                        },
                    )
                    continue

                if mtype == "cancel":
                    req_id = str(msg.get("req_id", ""))
                    if req_id and req_id in session.active_cancel_events:
                        session.active_cancel_events[req_id].set()
                    else:
                        for ev in session.active_cancel_events.values():
                            ev.set()
                    # Only interrupt Glitter GPU if THIS client currently owns the GPU slot
                    # (never interrupt another active client in multi-client mode!).
                    if self.arbiter.current_owner_conn_id == session.conn_id:
                        asyncio.create_task(
                            http_json_call(self.glitter_host, self.glitter_port, "POST", "/v1/chat/interrupt", timeout=2.0)
                        )
                    await ws_send_json(writer, send_lock, {"type": "cancelled", "req_id": req_id})
                    continue

                # Dispatch GPU operations asynchronously so `cancel` & live binary frames are processed immediately!
                t = asyncio.create_task(self._dispatch_message(session, msg, writer, send_lock))
                running_tasks.add(t)
                t.add_done_callback(running_tasks.discard)
        finally:
            if session is not None:
                for ev in session.active_cancel_events.values():
                    ev.set()
                self.pool.release(conn_id)
            for t in list(running_tasks):
                t.cancel()

    async def _dispatch_message(
        self,
        session: ClientSession,
        msg: dict[str, Any],
        writer: asyncio.StreamWriter,
        send_lock: asyncio.Lock,
    ) -> None:
        mtype = msg.get("type", "")
        req_id = str(msg.get("req_id", ""))
        cancel_ev = asyncio.Event()
        if req_id:
            session.active_cancel_events[req_id] = cancel_ev

        try:
            if mtype == "warm":
                await self._handle_warm(session, req_id, msg, cancel_ev, writer, send_lock)
            elif mtype == "systemone":
                await self._handle_systemone(session, req_id, msg, cancel_ev, writer, send_lock)
            elif mtype == "step":
                await self._handle_coalesced_step(session, req_id, msg, cancel_ev, writer, send_lock)
            else:
                await ws_send_json(writer, send_lock, {"type": "error", "req_id": req_id, "error": f"unknown type {mtype}"})
        except asyncio.CancelledError:
            await ws_send_json(writer, send_lock, {"type": "cancelled", "req_id": req_id})
        except Exception as exc:
            await ws_send_json(writer, send_lock, {"type": "error", "req_id": req_id, "error": str(exc)})
        finally:
            if req_id:
                session.active_cancel_events.pop(req_id, None)

    async def _handle_warm(
        self,
        session: ClientSession,
        req_id: str,
        msg: dict[str, Any],
        cancel_ev: asyncio.Event,
        writer: asyncio.StreamWriter,
        send_lock: asyncio.Lock,
    ) -> None:
        bank = session.primary_bank
        body: dict[str, Any] = {
            "model": msg.get("model", "qwen4-35b-a3b"),
            "messages": msg.get("messages", []),
            "reasoning_effort": msg.get("reasoning_effort", "off"),
            "skip_thinking": msg.get("reasoning_effort", "off") == "off",
            "kv_bank": bank,
            "priority": "foreground",
        }
        warm_tools = msg.get("tools")
        if warm_tools:
            body["tools"] = warm_tools
        queue_ms = await self.arbiter.acquire_slot(session.conn_id, cancel_ev)
        try:
            status, obj = await http_json_call(
                self.glitter_host,
                self.glitter_port,
                "POST",
                "/v1/chat/warm",
                payload=body,
                headers={"x-lloom-request-class": "foreground", "x-sparklive-bank": str(bank)},
                cancel_ev=cancel_ev,
            )
        finally:
            self.arbiter.release_slot(session.conn_id)
        await ws_send_json(
            writer,
            send_lock,
            {"type": "warm_result", "req_id": req_id, "status": status, "kv_bank": bank, "queue_ms": round(queue_ms, 2), "body": obj},
        )

    async def _handle_systemone(
        self,
        session: ClientSession,
        req_id: str,
        msg: dict[str, Any],
        cancel_ev: asyncio.Event,
        writer: asyncio.StreamWriter,
        send_lock: asyncio.Lock,
    ) -> None:
        body = dict(msg.get("payload", {}))
        if msg.get("use_cached_frame") and session.latest_frame.q4_jpeg:
            body["images"] = [session.latest_frame.watch_data_url()]
        queue_ms = await self.arbiter.acquire_slot(session.conn_id, cancel_ev)
        try:
            status, obj = await http_json_call(
                self.sc_host,
                self.sc_port,
                "POST",
                "/v1/systemone",
                payload=body,
                cancel_ev=cancel_ev,
            )
        finally:
            self.arbiter.release_slot(session.conn_id)
        await ws_send_json(
            writer,
            send_lock,
            {"type": "systemone_result", "req_id": req_id, "status": status, "queue_ms": round(queue_ms, 2), "body": obj},
        )

    async def _handle_coalesced_step(
        self,
        session: ClientSession,
        req_id: str,
        msg: dict[str, Any],
        cancel_ev: asyncio.Event,
        writer: asyncio.StreamWriter,
        send_lock: asyncio.Lock,
    ) -> None:
        """Executes SparkScore vision watch (optional) + Q435B SSE streaming in ONE client RTT."""
        t_step0 = time.perf_counter()
        watch_cfg = msg.get("watch")
        chat_cfg = msg.get("chat") or {}
        goal_done_threshold = float(msg.get("goal_done_threshold", 0.94))
        allow_done_short_circuit = bool(msg.get("allow_done_short_circuit", True))
        step_number = int(msg.get("step", 1))
        speed_mode = str(msg.get("speed_mode", "turbo"))
        consecutive_no_effect = int(msg.get("consecutive_no_effect", 0))

        frame = session.latest_frame
        # Pre-compute Base64/JSON strings BEFORE acquiring GPU lock so queued clients overlap CPU prep with GPU compute!
        watch_data_url = frame.watch_data_url() if (watch_cfg and frame.q4_jpeg) else ""
        q4_data_url = frame.q4_data_url() if frame.q4_jpeg else ""
        watch_obj: dict[str, Any] | None = None
        sc_ms = 0.0
        queue_ms = await self.arbiter.acquire_slot(session.conn_id, cancel_ev)

        try:
            # 1. Optional Board 1 SparkScore Vision Watch on localhost loopback!
            if watch_cfg and watch_data_url:
                watch_body = {
                    "model": watch_cfg.get("model", "sparkscore-d3"),
                    "state": watch_cfg.get("state", ""),
                    "images": [watch_data_url],
                    "remember": False,
                    "questions": watch_cfg.get("questions", {}),
                }
                sc_status, sc_resp = await http_json_call(
                    self.sc_host,
                    self.sc_port,
                    "POST",
                    "/v1/systemone",
                    payload=watch_body,
                    cancel_ev=cancel_ev,
                )
                if sc_status == 200:
                    watch_obj = sc_resp
                    sc_ms = float(sc_resp.get("timing", {}).get("engine_ms", 0.0))
                    await ws_send_json(
                        writer,
                        send_lock,
                        {"type": "watch_result", "req_id": req_id, "body": sc_resp},
                    )
                    answers = sc_resp.get("answers", {})
                    blocker = answers.get("screen_blocker", {}).get("choice", "none")
                    blocker_conf = float(answers.get("screen_blocker", {}).get("confidence", 0.0))
                    goal_p = float(answers.get("goal_achieved", {}).get("noul", 0.0))
                    route = answers.get("next_route", {}).get("choice", "act_fast")

                    # Early-stop right on GB10 without wasting a Q435B call!
                    if blocker in ("auth_prompt", "captcha_or_bot_check") and blocker_conf >= 0.65:
                        total_ms = (time.perf_counter() - t_step0) * 1000.0
                        self.arbiter.record_step(total_ms, 0.0, sc_ms)
                        await ws_send_json(
                            writer,
                            send_lock,
                            {"type": "step_short_circuit", "req_id": req_id, "reason": blocker, "queue_ms": round(queue_ms, 2)},
                        )
                        return
                    if (
                        allow_done_short_circuit
                        and step_number > 1
                        and goal_p >= goal_done_threshold
                        and route == "done"
                    ):
                        total_ms = (time.perf_counter() - t_step0) * 1000.0
                        self.arbiter.record_step(total_ms, 0.0, sc_ms)
                        await ws_send_json(
                            writer,
                            send_lock,
                            {"type": "step_short_circuit", "req_id": req_id, "reason": "goal_achieved", "goal_prob": goal_p, "queue_ms": round(queue_ms, 2)},
                        )
                        return

            # 2. Pick KV bank honoring multi-client pin + escalation bank (ZERO prefix eviction!)
            want_careful = speed_mode == "careful"
            if watch_obj:
                ans = watch_obj.get("answers", {})
                route = ans.get("next_route", {}).get("choice", "act_fast")
                route_conf = float(ans.get("next_route", {}).get("confidence", 0.0))
                blocker = ans.get("screen_blocker", {}).get("choice", "none")
                if speed_mode == "balanced" and (route == "act_careful" or blocker in ("error_banner", "modal_dialog") or consecutive_no_effect >= 1):
                    want_careful = True
                elif speed_mode == "turbo" and ((route == "act_careful" and route_conf >= 0.65) or consecutive_no_effect >= 1):
                    want_careful = True
            elif speed_mode in ("turbo", "balanced") and consecutive_no_effect >= 1:
                want_careful = True

            if want_careful and session.escalation_bank is not None:
                kv_bank = session.escalation_bank
                effort = "low"
            else:
                kv_bank = session.primary_bank
                effort = "low" if (speed_mode == "careful" and session.escalation_bank is None) else "off"

            raw_msgs = chat_cfg.get("messages", [])
            if q4_data_url:
                raw_msgs = self._inject_frame_into_messages(raw_msgs, q4_data_url)

            req_max_tokens = int(chat_cfg.get("max_tokens", 96 if not chat_cfg.get("tools") else (192 if effort == "off" else 512)))
            # When escalating to reasoning_effort="low" (Bank 1), Q435B emits thinking tokens before
            # the action line — always guarantee >= 512 tokens so thinking never truncates the action!
            effective_max_tokens = max(req_max_tokens, 512) if effort != "off" else max(req_max_tokens, 96)

            chat_body: dict[str, Any] = {
                "model": chat_cfg.get("model", "qwen4-35b-a3b"),
                "messages": raw_msgs,
                "reasoning_effort": effort,
                "skip_thinking": effort == "off",
                "kv_bank": kv_bank,
                "max_tokens": effective_max_tokens,
                "temperature": float(chat_cfg.get("temperature", 0.1)),
                "stream": True,
                "priority": "foreground",
            }
            if chat_cfg.get("tools"):
                chat_body["tools"] = chat_cfg["tools"]
                chat_body["tool_choice"] = chat_cfg.get("tool_choice", "auto")
            if "dflash2_verify_rows" in chat_cfg and chat_cfg["dflash2_verify_rows"] is not None:
                chat_body["dflash2_verify_rows"] = int(chat_cfg["dflash2_verify_rows"])

            async def forward_chunk(chunk_obj: dict[str, Any]) -> None:
                await ws_send_json(writer, send_lock, {"type": "chat_chunk", "req_id": req_id, "chunk": chunk_obj})

            status, meta = await http_sse_chat(
                self.glitter_host,
                self.glitter_port,
                payload=chat_body,
                headers={"x-lloom-request-class": "foreground", "x-sparklive-bank": str(kv_bank)},
                cancel_ev=cancel_ev,
                on_sse_json=forward_chunk,
            )
            total_ms = (time.perf_counter() - t_step0) * 1000.0
            tps = float(meta.get("timing", {}).get("tok_per_sec", 0.0))
            self.arbiter.record_step(total_ms, tps, sc_ms)
            session.steps_completed += 1

            await ws_send_json(
                writer,
                send_lock,
                {
                    "type": "step_done",
                    "req_id": req_id,
                    "status": status,
                    "kv_bank": kv_bank,
                    "reasoning_effort": effort,
                    "queue_ms": round(queue_ms, 2),
                    "hub_total_ms": round(total_ms, 2),
                    "meta": meta,
                },
            )
        finally:
            self.arbiter.release_slot(session.conn_id)


async def run_server(args: argparse.Namespace) -> None:
    hub = TripleLindyHub(
        glitter_host=args.glitter_host,
        glitter_port=args.glitter_port,
        sparkscore_host=args.sparkscore_host,
        sparkscore_port=args.sparkscore_port,
        max_clients=args.max_clients,
        allow_overflow=args.allow_overflow,
    )
    server = await asyncio.start_server(hub.handle_connection, args.host, args.port, backlog=64)
    addrs = ", ".join(str(s.getsockname()) for s in (server.sockets or []))
    print(
        f"[triplelindy-hub] Listening on {addrs} -> Glitter {args.glitter_host}:{args.glitter_port} "
        f"(max_clients={args.max_clients}, allow_overflow={args.allow_overflow})",
        flush=True,
    )
    async with server:
        await server.serve_forever()


def main() -> None:
    parser = argparse.ArgumentParser(description="Co-located GB10 binary WebSocket hub for TripleLindy")
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8792)
    parser.add_argument("--glitter-host", default="127.0.0.1")
    parser.add_argument("--glitter-port", type=int, default=8791)
    parser.add_argument("--sparkscore-host", default=None)
    parser.add_argument("--sparkscore-port", type=int, default=None)
    parser.add_argument("--max-clients", type=int, default=3, help="Max concurrent KV-pinned clients on 1 GB10 (1..3)")
    parser.add_argument("--allow-overflow", action="store_true", help="Queue clients beyond 3 on shared Bank 2")
    args = parser.parse_args()
    try:
        asyncio.run(run_server(args))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
