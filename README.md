<!-- SPDX-License-Identifier: Apache-2.0 -->
<p align="center"><img src="docs/assets/banner.gif" alt="TripleLindy: open-source real-time macOS computer use powered by Glitter with SparkScore and Q435B." width="100%"></p>

# TripleLindy

**Open-source, local-first real-time macOS computer use on one NVIDIA DGX Spark (GB10 / SM121), powered by [Glitter](https://github.com/Enntity/glitter) with two Sparkles: `sparkscore` (`d3-ultra` 27B NVFP4 + ViT) and `q435b` (`Qwen4-35B-A3B` NVFP4/MXFP8 + DFlash2 + ViT).**

Named after Thornton Melon's three-board dive in *Back to School* (1986). OpenAI's Skydive puts voice-and-vision desktop control behind ChatGPT Pro and a closed cloud loop. TripleLindy bounces across three boards on hardware you own:

1. **Board 1 — `sparkscore` (`POST /v1/systemone`, zero generated tokens):** watches live screen frames (`remember: false`), checks goal completion and blockers (`auth_prompt`, `captcha_or_bot_check`, `loading`), evaluates risky actions against a cached safety Knowledge Pack, and checks partial live speech to start reversible steps before you finish talking.
2. **Board 2 — `q435b` KV Bank 0 (`reasoning_effort: "off"`, pre-warmed via `/v1/chat/warm`):** reflex lane for ordinary clicks, typing, scrolling, hotkeys, and on-screen annotations.
3. **Board 3 — `q435b` KV Bank 1 (`reasoning_effort: "low"`):** escalation lane used only when `sparkscore` routes a dense, broken, or ambiguous screen to `act_careful`, keeping Bank 0's prefix cache intact.

Because Glitter's `sparkqwen` chat encoder prepends `"Reasoning effort is set to <eff>."` at the start of the prompt, toggling reasoning effort on one KV bank wipes the prefix cache. Separating Bank 0 (`off`) and Bank 1 (`low`), keeping conversation history text-only, and placing the live screenshot exclusively in the final user message lets Glitter's Slot 0 (system + tools) and Slot 1 (text history) checkpoints hit across steps.

## What you get

- **Native macOS floating pill + click-through overlay (`Sources/TripleLindyApp`):** SwiftUI/AppKit menu bar app with `Control+Space` global hotkey, top-center non-activating floating pill, live `q435b` tok/s, `sparkscore` latency, and Hub KV-bank (`B0 · 1/3`) readout, inline safety confirmation banner, animated click ripples, and persistent `annotate` rings/boxes/arrows. Both windows set `sharingType = .none` and are excluded from ScreenCaptureKit so the HUD never shows up in screenshots.
- **Micro-optimized macOS computer-control bridge (`Sources/TripleLindyCore`):** persistent 20 fps `SCStream` zero-copy `420f` NV12 IOSurface ring slot, `4.4 µs` Plane-0 `LumaGrid` visual-change detector for event-driven post-action settle (replacing fixed sleeps), parallel dual-scale Metal GPU JPEG encoding (`1.96 ms` p50 for `1024×640` + `640×416` simultaneously), batched `AXUIElementCopyMultipleAttributeValues` (50 ms Mach IPC timeout, 20 ms BFS cap, frontier children pruned) running concurrently (`async let`) with capture, pre-allocated `CGEventSource` with 16-UTF16 batched Unicode typing, and a lock-minimized `CGEventTap` takeover monitor.
- **Co-located GB10 Binary WebSocket Hub (`hub/triplelindy_hub.py`, `:8792`, `/ws/dive`):** zero-dependency Python `asyncio` RFC 6455 server sitting alongside Glitter (`127.0.0.1:8791`). Receives raw binary JPEG frames with pipelined `NO_ACK` framing (`-25%` wire bytes, zero Base64 bloat over LAN/WAN), coalesces SparkScore Watch + streaming Q435B SSE in a single Mac-to-Spark round-trip, and pins 1–3 concurrent Mac clients to Glitter's 3 physical Q435B KV banks (`0, 1, 2`) with zero cross-client prefix eviction.
- **Compact 1-line reflex action protocol (`SystemPrompts.parseCompactActions`):** Bank 0 reflex mode emits 5–10 token actions (`click(919,79)`, `open("Safari")`, `key("cmd+l")`) instead of 39–56 token XML `<tool_call>` blocks — cutting decode latency `7×–20×` (`21.5–84.6 ms` vs `380–573 ms`) and cold Slot-0 warm time `5.1×` (`148 ms` vs `762 ms`) while keeping `1/1000` normalized coordinate precision. Bank 1 escalation retains full structured tool calling when needed.
- **Voice with no extra Sparkles required (`VoiceController.swift`):** on-device Apple Speech (`SFSpeechRecognizer` + `AVAudioEngine` hardware AEC) streams partial transcripts while you talk. If your Glitter box also loads `parakeet` or `drama3`, `GlitterClient` supports `/v1/audio/transcriptions` and `/v1/audio/speech` too.
- **CLI (`Sources/triplelindy-cli`):** `triplelindy check`, `warm`, `watch`, `run`, `bench-mac`, and `permissions` (supports both `--hub-url ws://<spark>:8792/ws/dive` and direct `--url http://<spark>:8791`).
- **Single-Spark Glitter + Hub deployment (`spark/`):** bundle manifest, `start-spark.sh` (`install|serve|hub|all|smoke`, optional `--display-carveout`), Dockerfile, and `docker-compose.yml`.
- **Local simulator & benchmark suite (`tools/`):** `mock_glitter.py` tests the Mac client and Hub without a Spark; `bench_hub.py` and `bench_spark_suite.py` measure resolution scaling, DFlash2 verify width, Direct HTTP vs Binary Hub transport, dual-bank KV isolation, 1–4 client scaling, and Knowledge Pack gating.

## Before you start

- **Hardware:** one macOS 14+ Mac for the desktop client, and one NVIDIA DGX Spark (GB10, 128 GB unified memory) running Glitter with `sparkscore` and `qwen4` (`q435b`). You can try the client without a Spark using `tools/mock_glitter.py`.
- **Models come as packs, each under its own license.** This repository holds no weights. `./spark/start-spark.sh install` calls `glitter install sparkscore qwen4`, which downloads published packs from Hugging Face, verifies SHA-256 checksums, and prints each pack's license (`d3-ultra` is Apache-2.0; check the `Qwen4-35B-A3B` pack manifest for its upstream terms).
- **macOS permissions:** live screen capture and desktop input require explicit Screen Recording and Accessibility grants (plus Microphone and Speech Recognition for voice). Run `triplelindy permissions --request` or grant them from the pill drawer.
- **No access control on Glitter by default:** `glitter serve-presence` listens without authentication (`--host 0.0.0.0`). Run it on a trusted LAN/Tailscale network, bind to `127.0.0.1`, or tunnel port `8791` over SSH (`ssh -N -L 8791:127.0.0.1:8791 you@your-spark`).

## Measured Single-Spark Performance

All numbers below were measured on **one NVIDIA RTX Spark N1X** (SM 12.1 Blackwell, 48 SMs, 6144 CUDA cores, 110.5 GiB UMA, 24 MiB L2) running **Glitter 0.3.0** with both `sparkscore-d3` (`16.02 GiB` NVFP4 W4A4 + ViT) and `qwen4-35b-a3b` (`21.23 GiB` NVFP4/MXFP8 + `19.07 GiB` GPU-resident PLE + `539.9 MiB` 3-bank DFlash2 + CUDA graphs; `67.4 GiB` GPU memory used, `19.75 s` cold load). The Mac client ran release Swift on an **Apple M2 Max** over a `14.5 ms` average RTT Tailscale link alongside a zero-RTT on-host baseline. Full JSON receipts live in [results/single-spark-n1x-2026-12-16.json](results/single-spark-n1x-2026-12-16.json).

### Mac Computer-Control Bridge (`triplelindy bench-mac`, `n = 25`, `1280×800` high-entropy NV12)

| Operation | Median (`p50`) | Notes |
|---|---:|---|
| `LumaGrid` 32×18 NV12 visual diff | **0.0044 ms** | Direct Plane-0 Y reads for event-driven settle |
| Metal GPU JPEG `1024×640` (`q=0.72`) | **1.90 ms** | Action frame for Q435B |
| Metal GPU JPEG `640×416` (`q=0.65`) | **1.36 ms** | Watch frame for SparkScore |
| Parallel dual-scale (`1024×640` + `640×416`) | **1.96 ms** | vs `3.26 ms` sequential (runs concurrently with batched AX) |

### Compact 1-Line Reflex Protocol vs XML `<tool_call>` (`1024×640`, Bank 0, `14.5 ms` RTT)

| Protocol | Output tokens | Decode `p50` | End-to-end wall `p50` | Bank 0 cold warm |
|---|---:|---:|---:|---:|
| OpenAI XML `tools` (`click` with `label`) | 56 tok | `573.3 ms` | `728.2 ms` | `762.1 ms` (`1,762` prompt tok) |
| OpenAI XML `tools` (`click` required `x,y` only) | 39 tok | `379.7 ms` | `664.2 ms` | `762.1 ms` |
| **Compact 1-line reflex (`click(919,79)`)** | **9 tok** | **61.5 ms** | **341.1 ms** | **148.4 ms** (`208` prompt tok) |
| **Compact 1-line reflex (`open("Safari")` / `key("cmd+l")`)** | **5 tok** | **21.5 ms** | **322.6 ms** | **148.4 ms** |

On a 24-pixel corner target at normalized `(920, 80)`, `q435b` Bank 0 (`reasoning_effort: "off"`) hit `(919, 79)` at `1024×640` and `(920, 78)` at `768×480`.

### Resolution Sweep (`n = 5` warm runs per point, Compact Reflex Q435B + SparkScore Watch)

| Resolution | ViT tokens | SparkScore Watch (`engine_ms`) | Q435B zero-RTT wall (`vis / pre / dec`) | Q435B `14.5 ms` RTT wall |
|---|---:|---:|---:|---:|
| **`512×320`** (default Watch) | 160 | **139.7–146.0 ms** | `192.8 ms` (`12.4 / 76.4 / 101.2`) | `239.2 ms` |
| `640×416` | 260 | `177.1–185.0 ms` | `201.2 ms` (`19.6 / 92.9 / 85.6`) | `274.6 ms` |
| `768×480` | 360 | `196.8–204.8 ms` | `217.0 ms` (`27.9 / 100.6 / 84.4`) | `310.3 ms` |
| `896×576` | 504 | `262.8–271.6 ms` | `246.8 ms` (`43.5 / 118.7 / 81.3`) | `332.2 ms` |
| **`1024×640`** (default Action) | 640 | `317.9–327.0 ms` | **283.0 ms** (`63.6 / 130.7 / 84.6`, `130.1 tok/s`) | **364.7 ms** |
| `1280×800` (Careful Bank 1) | 1000 | `463.3–471.5 ms` | `379.9 ms` (`113.8 / 172.0 / 88.6`) | `501.3 ms` |

- **SparkScore Knowledge Pack Safety Gate** (`3` questions, cached FP8 UMA pack): `93.4–107.6 ms` warm engine (`130–141 ms` over `14.5 ms` RTT).
- **Direct HTTP/1.1 Base64 vs Pipelined Binary WebSocket Hub** (`n = 5` full `512×320` Watch + `1024×640` Compact Q435B steps over `14.5 ms` RTT): Direct HTTP `555.9 ms` p50 / `680.3 ms` p95 (`383 KB` wire) vs Binary Hub **`499.7 ms` p50 / `518.4 ms` p95 (`287 KB` wire, `-25.1%` bytes, `-161.9 ms` p95 tail)**. Step-1 Turbo TTFA (no watch): **`368.4 ms`**.
- **DFlash2 verify width (`1024×640`):** Glitter's default adaptive mode (`0`: `94.2 tok/s`, `2.11×` avg accept) beat fixed widths `4` (`84.7 tok/s`), `6` (`91.5 tok/s`), and `8` (`85.8 tok/s`).
- **Dual-bank KV isolation:** escalating step 3 to Bank 1 (`reasoning_effort: "low"`, `1,312–1,426 ms`) preserved `198/198` cached prompt tokens on Bank 0 at step 4 (`preserved = true`).

### Multi-Client Scaling on One Spark (KV Banks `0, 1, 2` Pinned, `steps = 4`/client)

| Concurrent Mac clients | KV banks pinned | Pure Reflex `1024×640` (`p50 / p95`, zero-RTT) | Pure Reflex `1024×640` (`p50 / p95`, `14.5 ms` RTT) | Full Watch + Action (`p50 / p95`, `14.5 ms` RTT) |
|---:|---|---:|---:|---:|
| **1 client** | `[0]` (+ B1 escalation) | **304.1 / 331.3 ms** (`3.21 steps/s`) | **373.1 / 379.5 ms** (`2.57 steps/s`) | **531.1 / 551.9 ms** (`1.84 steps/s`) |
| **2 clients** | `[0, 1]` (+ shared B2 esc) | **605.7 / 663.0 ms** (`3.17 agg/s`) | **581.2 / 630.3 ms** (`3.20 agg/s`) | **866.5 / 908.0 ms** (`2.23 agg/s`) |
| **3 clients** | `[0, 1, 2]` (reflex only) | **904.8 / 1,026.2 ms** (`3.15 agg/s`) | **873.9 / 949.5 ms** (`3.15 agg/s`) | `1,339.9 / 1,378.2 ms` (`2.24 agg/s`) |
| **4 clients** | `3 admitted, 1 rejected` | Rejected at UX cap (protects active 3) | `889.5 / 970.4 ms` for active 3 | `1,345.8 / 1,369.7 ms` for active 3 |

**Honest limits:** One GB10/N1X GPU serializes inference (`FairGpuArbiter`), so latency scales linearly with concurrent active steps. For Skydive-grade sub-second responsiveness, **1–2 concurrent clients** stay under `910 ms` even with full 27B Vision Watch enabled; **3 concurrent clients** stay sub-second (`874 ms` p50) in pure reflex mode and reach `~1.34 s` with Watch enabled. Beyond 3 clients, Glitter has no 4th KV bank, so the Hub rejects the 4th connection by default (`--max-clients 3`, override with `--allow-overflow`) rather than thrashing active users' prefix caches. Bank 1 careful escalation (`reasoning_effort: "low"`) adds `~1.3–1.4 s` when triggered on ambiguous screens.

## Quickstart

### 1. Start Glitter (`sparkscore` + `q435b`) + Binary Hub (`:8792`) on your Spark

Using a local `glitter` binary on the Spark (starts Glitter on `:8791` AND `triplelindy-hub` on `:8792`):

```bash
git clone https://github.com/Enntity/triplelindy.git
cd triplelindy
./spark/start-spark.sh install
./spark/start-spark.sh all
```

Or with Docker Compose on the Spark:

```bash
docker compose -f spark/docker-compose.yml run --rm install
docker compose -f spark/docker-compose.yml up -d glitter hub
```

Smoke-test both Sparkles and the Hub from the Spark:

```bash
./spark/start-spark.sh smoke
```

No DGX Spark handy yet? Start the zero-dependency mock Glitter server on your Mac:

```bash
python3 tools/mock_glitter.py --port 8791 --scenario annotate
python3 hub/triplelindy_hub.py --port 8792 --glitter-port 8791
```

### 2. Build and run on macOS

Connect via the low-latency Binary WebSocket Hub (`--hub-url ws://<your-spark>:8792/ws/dive`) or direct HTTP (`--url http://<your-spark>:8791`):

```bash
swift test
swift run triplelindy bench-mac
swift run triplelindy check --hub-url ws://<your-spark>:8792/ws/dive
swift run triplelindy warm  --hub-url ws://<your-spark>:8792/ws/dive
```

Dry-run a goal from the CLI (captures the screen, queries SparkScore and Q435B, prints step telemetry, injects zero real clicks):

```bash
swift run triplelindy run "Find where dark mode is in System Settings" \
  --hub-url ws://<your-spark>:8792/ws/dive \
  --dry-run
```

Build and launch the native macOS floating pill app (`dist/TripleLindy.app`):

```bash
./tools/build-app.sh
open dist/TripleLindy.app
```

Press **`Control + Space`** anywhere on macOS to focus the floating command pill (or press `Control + Space`, `Esc`, or move your mouse to take over immediately during a run).

### Split-Spark mode (optional)

If you run `glitter serve-sparkscore` on one Spark (`:8015`) and `q435b` on another (`:8791`), pass both URLs:

```bash
swift run triplelindy run "Open Safari and search for DGX Spark specs" \
  --q435b-url http://spark-a:8791 \
  --sparkscore-url http://spark-b:8015
```

## Safety and limits

- **No CAPTCHA or credential automation:** both deterministic local checks (`SafetyPolicy.localHardStopReason`) and SparkScore's `screen_blocker` pause immediately and hand control back to you on CAPTCHAs, Keychain/SecurityAgent prompts, and password or checkout submissions.
- **macOS client only for now:** the desktop client targets macOS 14+ using ScreenCaptureKit, Accessibility, and `CGEvent`. The Glitter server side targets Linux/CUDA SM121 (NVIDIA DGX Spark GB10).
- **Architecture details:** see [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the Slot 0 / Slot 1 prefix-cache layout, KV bank separation, and takeover path.

## Repository layout

| Path | Contents |
|---|---|
| `Sources/TripleLindyCore/` | Glitter HTTP/SSE client + native `HubGlitterClient` WebSocket client, three-board agent loop, compact reflex action parser, safety Knowledge Pack, continuous NV12 ScreenCaptureKit + parallel Metal JPEG encoder, batched Accessibility inspector, `CGEvent` actuator, takeover monitor, and voice controller. |
| `Sources/TripleLindyApp/` | Native macOS menu bar app, non-activating top-center floating pill (direct HTTP or `ws://` Hub + KV bank HUD badge), click-through screen overlay, and `Control+Space` global hotkey. |
| `Sources/triplelindy-cli/` | Terminal CLI (`check`, `warm`, `watch`, `run`, `bench-mac`, `permissions`). |
| `hub/` | Co-located zero-dependency Python `asyncio` binary WebSocket Hub (`triplelindy_hub.py`) with pipelined frame ingest, single-RTT coalesced steps, and 1–3 client KV-bank pinning. |
| `Tests/TripleLindyTests/` | Unit and integration tests covering coordinate mapping, Slot 0/1 KV layout, SSE tool-call streaming, compact reflex action parsing, NV12 `LumaGrid` + Metal encoding, pipelined Hub protocol, safety gating, Bank 0→1 escalation, early-start, and takeover cancellation. |
| `spark/` | Single-Spark Glitter + Hub bundle, installer/launcher script, Dockerfile, and `docker-compose.yml`. |
| `tools/` | Local mock Glitter server (`mock_glitter.py`), HTTP/Hub/full-suite benchmarks (`bench_glitter.py`, `bench_hub.py`, `bench_spark_suite.py`), and `.app` bundler (`build-app.sh`). |
| `results/` | Sanitized single-Spark measured benchmark receipts. |
| `docs/` | Architecture notes and Enntity arcade banner card renderer (`docs/assets/`). |

## Ecosystem

- **[Glitter](https://github.com/Enntity/glitter)** — Minimal C++20/CUDA SM121 multi-model inference runtime with dynamic Sparkle plugins (`sparkscore`, `sparkqwen`, `drama3`, `flashhead`, `parakeet`, `ltx25`, `qwen_image`).
- **[SparkScore](https://github.com/Enntity/sparkscore)** — Typed, calibrated System One decisions (`d3-ultra` 27B NVFP4 + ViT) on one DGX Spark.
- **[SparkLive](https://github.com/Enntity/sparklive)** — Open-source real-time voice and 25 fps neural video avatar stack powered by Glitter.

## License

Apache License 2.0 ([LICENSE](LICENSE), [NOTICE](NOTICE)). Copyright 2026 Enntity Labs.
