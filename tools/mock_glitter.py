#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Zero-dependency local mock Glitter server simulating `sparkscore` + `q435b`.

Run this on any Mac without a DGX Spark to exercise the TripleLindy floating pill,
screen annotations, click ripples, safety confirmation banner, and CLI end-to-end:

    python3 tools/mock_glitter.py --port 8791 --scenario annotate
    TRIPLELINDY_GLITTER_URL=http://127.0.0.1:8791 swift run triplelindy check
    TRIPLELINDY_GLITTER_URL=http://127.0.0.1:8791 swift run triplelindy run "Show me the menu bar" --dry-run
"""

from __future__ import annotations

import argparse
import hashlib
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any


class MockGlitterState:
    def __init__(self, scenario: str, latency_scale: float) -> None:
        self.scenario = scenario
        self.latency_scale = max(0.0, latency_scale)
        self.lock = threading.Lock()
        self.knowledge_hashes: set[str] = set()
        self.warm_banks: set[int] = set()
        self.chat_turn: int = 0
        self.interrupted_count: int = 0


def _sleep(ms: float, scale: float) -> None:
    if scale > 0 and ms > 0:
        time.sleep((ms / 1000.0) * scale)


def make_handler(state: MockGlitterState):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args: Any) -> None:
            print(f"[mock-glitter] {self.address_string()} - {fmt % args}", flush=True)

        def _read_json(self) -> dict[str, Any]:
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b"{}"
            try:
                return json.loads(raw.decode("utf-8"))
            except Exception:
                return {}

        def _send_json(self, code: int, payload: dict[str, Any]) -> None:
            body = json.dumps(payload).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self) -> None:
            if self.path == "/health":
                self._send_json(
                    200,
                    {
                        "ok": True,
                        "product": "TripleLindy Mock Glitter",
                        "runtime": "glitter-sm121-sparkles-mock",
                        "device": "Mock NVIDIA GB10 (SM 12.1)",
                        "capabilities": {
                            "llm": True,
                            "scorer": True,
                            "stt": False,
                            "tts": False,
                        },
                        "weight_arena_gib": 39.34,
                        "mem_avail_gib": 58.2,
                        "loaded_sparkles": [
                            {"arch": "sparkscore", "name": "sparkscore-d3"},
                            {"arch": "sparkqwen", "name": "qwen4-35b-a3b"},
                        ],
                    },
                )
                return

            if self.path == "/v1/models":
                self._send_json(
                    200,
                    {
                        "object": "list",
                        "data": [
                            {"id": "qwen4-35b-a3b", "owned_by": "enntity-glitter"},
                            {"id": "sparkqwen", "owned_by": "enntity-glitter"},
                            {"id": "sparkscore-d3", "owned_by": "enntity-glitter"},
                            {"id": "sparkscore-latest", "owned_by": "enntity-glitter"},
                        ],
                    },
                )
                return

            self._send_json(404, {"error": "not found"})

        def do_POST(self) -> None:
            if self.path == "/v1/chat/interrupt":
                with state.lock:
                    state.interrupted_count += 1
                self._send_json(200, {"ok": True, "interrupted": True})
                return

            body = self._read_json()

            if self.path == "/v1/chat/warm":
                bank = int(body.get("kv_bank", 0))
                _sleep(45.0, state.latency_scale)
                with state.lock:
                    already = bank in state.warm_banks
                    state.warm_banks.add(bank)
                self._send_json(
                    200,
                    {
                        "ok": True,
                        "usage": {
                            "prompt_tokens": 520,
                            "completion_tokens": 0,
                            "prompt_tokens_details": {"cached_tokens": 520 if already else 0},
                        },
                        "timing": {
                            "prefill_ms": 0.04 if already else 84.0,
                            "decode_ms": 0.0,
                            "tok_per_sec": 0.0,
                            "kv_bank": bank,
                        },
                    },
                )
                return

            if self.path == "/v1/systemone":
                self._handle_systemone(body)
                return

            if self.path == "/v1/chat/completions":
                self._handle_chat(body)
                return

            self._send_json(404, {"error": f"unknown route {self.path}"})

        def _handle_systemone(self, body: dict[str, Any]) -> None:
            questions = body.get("questions", {})
            state_txt = str(body.get("state", ""))
            knowledge = body.get("knowledge")
            images = body.get("images") or []

            pack_status = ""
            pack_tokens = 0
            if isinstance(knowledge, str) and knowledge:
                kh = hashlib.sha256(knowledge.encode("utf-8")).hexdigest()[:16]
                with state.lock:
                    if kh in state.knowledge_hashes:
                        pack_status = "held"
                    else:
                        state.knowledge_hashes.add(kh)
                        pack_status = "built"
                pack_tokens = max(120, len(knowledge.split()) * 2)

            engine_ms = 165.0 if images else (112.0 if pack_status != "built" else 220.0)
            _sleep(engine_ms * 0.25, state.latency_scale)

            answers: dict[str, Any] = {}
            for qname, qspec in questions.items():
                qtype = qspec.get("type", "noul")
                if qname == "goal_achieved":
                    done_prob = 0.92 if "Drew " in state_txt or "Opened " in state_txt else 0.08
                    answers[qname] = {"type": "noul", "noul": done_prob}
                elif qname == "action_took_effect":
                    answers[qname] = {"type": "noul", "noul": 0.94}
                elif qname == "screen_blocker":
                    answers[qname] = {
                        "type": "choice",
                        "choice": "none",
                        "confidence": 0.96,
                        "probabilities": {"none": 0.96, "modal_dialog": 0.02, "loading": 0.02},
                    }
                elif qname == "next_route":
                    route = "act_careful" if state.scenario == "careful" else "act_fast"
                    answers[qname] = {
                        "type": "choice",
                        "choice": route,
                        "confidence": 0.91,
                        "probabilities": {route: 0.91, "act_fast": 0.09 if route != "act_fast" else 0.91},
                    }
                elif qname == "risk":
                    is_risky = state.scenario == "confirm" or "delete" in state_txt.lower() or "send" in state_txt.lower()
                    answers[qname] = {
                        "type": "score",
                        "score": 0.82 if is_risky else 0.06,
                        "confidence": 0.91,
                        "legend": {"0": "safe", "1": "caution", "2": "destructive", "3": "forbidden"},
                        "probabilities": (
                            {"0": 0.02, "1": 0.10, "2": 0.78, "3": 0.10}
                            if is_risky
                            else {"0": 0.92, "1": 0.07, "2": 0.01, "3": 0.0}
                        ),
                    }
                elif qname == "needs_confirm":
                    is_risky = state.scenario == "confirm" or "delete" in state_txt.lower() or "send" in state_txt.lower()
                    answers[qname] = {"type": "noul", "noul": 0.89 if is_risky else 0.04}
                elif qname == "matches_goal":
                    answers[qname] = {"type": "noul", "noul": 0.95}
                elif qname == "intent_ready":
                    answers[qname] = {"type": "noul", "noul": 0.88}
                elif qname == "likely_destructive":
                    answers[qname] = {"type": "noul", "noul": 0.05}
                elif qtype == "noul":
                    answers[qname] = {"type": "noul", "noul": 0.5}
                elif qtype == "choice":
                    keys = list((qspec.get("criteria") or {"default": None}).keys())
                    answers[qname] = {
                        "type": "choice",
                        "choice": keys[0],
                        "confidence": 0.9,
                        "probabilities": {keys[0]: 0.9},
                    }
                else:
                    answers[qname] = {"type": "score", "score": 0.1, "confidence": 0.9, "probabilities": {"0": 0.9}}

            self._send_json(
                200,
                {
                    "model": "sparkscore-d3",
                    "answers": answers,
                    "usage": {"input_tokens": 680 if images else 310, "output_tokens": 0},
                    "timing": {
                        "render_ms": 1.2,
                        "engine_ms": engine_ms,
                        "answer_ms": 0.3,
                        "total_ms": engine_ms + 1.5,
                    },
                    "passes": 1,
                    "prefix_tokens": 640 if images else 280,
                    "pack_tokens": pack_tokens,
                    **({"pack": pack_status} if pack_status else {}),
                },
            )

        def _choose_tool_call(self, messages: list[dict[str, Any]], turn: int) -> tuple[str, dict[str, Any]]:
            tool_results = [m for m in messages if m.get("role") == "tool"]
            if len(tool_results) >= 1:
                return ("done", {"text": "Finished simulated TripleLindy demo run."})

            if state.scenario == "confirm":
                return ("click", {"x": 820, "y": 140, "label": "Delete Draft"})
            if state.scenario == "open-url":
                return ("open_url", {"url": "https://github.com/Enntity/glitter"})
            return (
                "annotate",
                {
                    "x": 500,
                    "y": 420,
                    "width": 160,
                    "height": 70,
                    "label": "TripleLindy Live Target",
                    "style": "ring",
                },
            )

        def _handle_chat(self, body: dict[str, Any]) -> None:
            stream = bool(body.get("stream", False))
            bank = int(body.get("kv_bank", 0))
            messages = body.get("messages", [])
            with state.lock:
                state.chat_turn += 1
                turn = state.chat_turn

            fn_name, fn_args = self._choose_tool_call(messages, turn)
            args_str = json.dumps(fn_args)
            timing = {
                "prefill_ms": 76.4,
                "decode_ms": 124.2,
                "vision_ms": 48.5,
                "tok_per_sec": 122.8 if bank == 0 else 96.4,
                "kv_bank": bank,
                "dflash2_steps": 6,
                "dflash2_accepted_tokens": 20,
                "dflash2_avg_accept": 3.33,
            }
            usage = {
                "prompt_tokens": 1140,
                "completion_tokens": 22,
                "total_tokens": 1162,
                "prompt_tokens_details": {"cached_tokens": 580},
            }

            if not stream:
                _sleep(110.0, state.latency_scale)
                self._send_json(
                    200,
                    {
                        "id": f"chatcmpl-mock-{turn}",
                        "object": "chat.completion",
                        "model": "qwen4-35b-a3b",
                        "choices": [
                            {
                                "index": 0,
                                "message": {
                                    "role": "assistant",
                                    "content": "",
                                    "tool_calls": [
                                        {
                                            "id": f"call_{turn}",
                                            "type": "function",
                                            "function": {"name": fn_name, "arguments": args_str},
                                        }
                                    ],
                                },
                                "finish_reason": "tool_calls",
                            }
                        ],
                        "usage": usage,
                        "timing": timing,
                    },
                )
                return

            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()

            chunks = [
                {
                    "id": f"chatcmpl-mock-{turn}",
                    "object": "chat.completion.chunk",
                    "model": "qwen4-35b-a3b",
                    "choices": [
                        {
                            "index": 0,
                            "delta": {
                                "role": "assistant",
                                "tool_calls": [
                                    {
                                        "index": 0,
                                        "id": f"call_{turn}",
                                        "type": "function",
                                        "function": {"name": fn_name, "arguments": ""},
                                    }
                                ],
                            },
                            "finish_reason": None,
                        }
                    ],
                },
                {
                    "id": f"chatcmpl-mock-{turn}",
                    "object": "chat.completion.chunk",
                    "model": "qwen4-35b-a3b",
                    "choices": [
                        {
                            "index": 0,
                            "delta": {
                                "tool_calls": [
                                    {
                                        "index": 0,
                                        "function": {"arguments": args_str},
                                    }
                                ]
                            },
                            "finish_reason": None,
                        }
                    ],
                },
                {
                    "id": f"chatcmpl-mock-{turn}",
                    "object": "chat.completion.chunk",
                    "model": "qwen4-35b-a3b",
                    "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}],
                    "usage": usage,
                    "timing": timing,
                },
            ]

            for ch in chunks:
                _sleep(25.0, state.latency_scale)
                self.wfile.write(f"data: {json.dumps(ch)}\n\n".encode("utf-8"))
                self.wfile.flush()
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()

    return Handler


def main() -> None:
    parser = argparse.ArgumentParser(description="Local mock Glitter server for TripleLindy")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8791)
    parser.add_argument("--scenario", choices=["annotate", "open-url", "confirm", "careful"], default="annotate")
    parser.add_argument("--latency-scale", type=float, default=1.0)
    args = parser.parse_args()

    st = MockGlitterState(scenario=args.scenario, latency_scale=args.latency_scale)
    srv = ThreadingHTTPServer((args.host, args.port), make_handler(st))
    print(f"TripleLindy mock Glitter listening on http://{args.host}:{args.port} (scenario={args.scenario})", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()


if __name__ == "__main__":
    main()
