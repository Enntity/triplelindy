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

- **Native macOS floating pill + click-through overlay (`Sources/TripleLindyApp`):** SwiftUI/AppKit menu bar app with `Control+Space` global hotkey, top-center non-activating floating pill, live `q435b` tok/s and `sparkscore` latency readout, inline safety confirmation banner, animated click ripples, and persistent `annotate` rings/boxes/arrows. Both windows set `sharingType = .none` and are excluded from ScreenCaptureKit so the HUD never shows up in screenshots.
- **Native macOS capture, Accessibility grounding, input, and takeover (`Sources/TripleLindyCore`):** ScreenCaptureKit capture scaled to 32-pixel-aligned ViT dimensions, `AXUIElement` interactive element centers mapped to Qwen4's `0..1000` grid, `CGEvent` injection stamped with a synthetic event signature (`0x544C494E44590001`), and a `CGEventTap` takeover monitor that cancels in-flight SSE generation if you move the mouse (`>42 px`), click, or press `Esc`.
- **Voice with no extra Sparkles required (`VoiceController.swift`):** on-device Apple Speech (`SFSpeechRecognizer` + `AVAudioEngine` hardware AEC) streams partial transcripts while you talk. If your Glitter box also loads `parakeet` or `drama3`, `GlitterClient` supports `/v1/audio/transcriptions` and `/v1/audio/speech` too.
- **CLI (`Sources/triplelindy-cli`):** `triplelindy check`, `warm`, `watch`, `run`, and `permissions`.
- **Single-Spark Glitter deployment (`spark/`):** bundle manifest, `start-spark.sh` installer/launcher/smoke-tester, Dockerfile, and `docker-compose.yml` for one NVIDIA DGX Spark (GB10 / SM121).
- **Local simulator & benchmark (`tools/`):** `mock_glitter.py` lets you test the Mac app and CLI without a Spark; `bench_glitter.py` measures live step latency against your Glitter server.

## Before you start

- **Hardware:** one macOS 14+ Mac for the desktop client, and one NVIDIA DGX Spark (GB10, 128 GB unified memory) running Glitter with `sparkscore` and `qwen4` (`q435b`). You can try the client without a Spark using `tools/mock_glitter.py`.
- **Models come as packs, each under its own license.** This repository holds no weights. `./spark/start-spark.sh install` calls `glitter install sparkscore qwen4`, which downloads published packs from Hugging Face, verifies SHA-256 checksums, and prints each pack's license (`d3-ultra` is Apache-2.0; check the `Qwen4-35B-A3B` pack manifest for its upstream terms).
- **macOS permissions:** live screen capture and desktop input require explicit Screen Recording and Accessibility grants (plus Microphone and Speech Recognition for voice). Run `triplelindy permissions --request` or grant them from the pill drawer.
- **No access control on Glitter by default:** `glitter serve-presence` listens without authentication (`--host 0.0.0.0`). Run it on a trusted LAN/Tailscale network, bind to `127.0.0.1`, or tunnel port `8791` over SSH (`ssh -N -L 8791:127.0.0.1:8791 you@your-spark`).

## How fast does an open model need to be?

A desktop action tool call (`click(x=542, y=318, label="Compose")`) is ~15–25 output tokens. Decode throughput stops being the sole bottleneck once you cross ~60–100 tok/s; what makes older agents feel sluggish is cold prefill of system prompts and screenshots, multi-turn image bloat, and generating prose just to check whether a click worked.

Published GB10 (SM121) measurements from [Glitter](https://github.com/Enntity/glitter) and [SparkScore](https://github.com/Enntity/sparkscore) show why pairing `sparkscore` and `q435b` in one process works:

| Sparkle | Published GB10 (SM121) measurement | Role in TripleLindy |
|---|---|---|
| `q435b` (`sparkqwen`, Qwen4-35B-A3B NVFP4/MXFP8 + DFlash2 + ViT) | `62.3 tok/s` K=1, `86–150 tok/s` DFlash2, `6,201–6,215 tok/s` prefill, `0.01–0.05 ms` exact prefix replay (`21.23 GiB` WeightArena) | Visual grounding and tool calls (Bank 0 `off` / Bank 1 `low`) |
| `sparkscore` (`d3-ultra` 27B NVFP4 + ViT) | `107 ms` p50 JevBench text, `111–151 ms` with cached Knowledge Pack, `154–218 ms` (`4.6–6.4 fps`) on live frames (`18.11 GiB` WeightArena) | Screen watch, early-exit verification, blocker detection, and safety gate |

Those figures are from the `glitter` and `sparkscore` repositories on a single 128 GB DGX Spark; your end-to-end step time depends on capture resolution, network hop between your Mac and Spark, and whether both Sparkles share one box or split across two (`--q435b-url` + `--sparkscore-url`). Measure your setup directly with `python3 tools/bench_glitter.py --url http://<your-spark>:8791`.

## Quickstart

### 1. Start Glitter (`sparkscore` + `q435b`) on your DGX Spark

Using a local `glitter` binary on the Spark:

```bash
git clone https://github.com/Enntity/triplelindy.git
cd triplelindy
./spark/start-spark.sh install
./spark/start-spark.sh serve
```

Or with Docker Compose on the Spark:

```bash
docker compose -f spark/docker-compose.yml run --rm install
docker compose -f spark/docker-compose.yml up -d glitter
```

Smoke-test both Sparkles from the Spark:

```bash
./spark/start-spark.sh smoke
```

No DGX Spark handy yet? Start the zero-dependency mock Glitter server on your Mac:

```bash
python3 tools/mock_glitter.py --port 8791 --scenario annotate
```

### 2. Build and run on macOS

```bash
swift test
swift run triplelindy check --url http://<your-spark>:8791
swift run triplelindy warm --url http://<your-spark>:8791
```

Dry-run a goal from the CLI (captures the screen, queries SparkScore and Q435B, prints step telemetry, injects zero real clicks):

```bash
swift run triplelindy run "Find where dark mode is in System Settings" \
  --url http://<your-spark>:8791 \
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
| `Sources/TripleLindyCore/` | Glitter HTTP/SSE client (`q435b` + `sparkscore`), three-board agent loop, safety Knowledge Pack, ScreenCaptureKit capture, Accessibility inspector, `CGEvent` actuator, takeover monitor, and voice controller. |
| `Sources/TripleLindyApp/` | Native macOS menu bar app, non-activating top-center floating pill, click-through screen overlay, and `Control+Space` global hotkey. |
| `Sources/triplelindy-cli/` | Terminal CLI (`check`, `warm`, `watch`, `run`, `permissions`). |
| `Tests/TripleLindyTests/` | Unit and integration tests covering coordinate mapping, Slot 0/1 KV layout, SSE tool-call streaming, safety gating, Bank 0→1 escalation, early-start, and takeover cancellation. |
| `spark/` | Single-Spark Glitter bundle, installer/launcher script, Dockerfile, and `docker-compose.yml`. |
| `tools/` | Local mock Glitter server (`mock_glitter.py`), live latency benchmark (`bench_glitter.py`), and `.app` bundler (`build-app.sh`). |
| `docs/` | Architecture notes and Enntity arcade banner card renderer (`docs/assets/`). |

## Ecosystem

- **[Glitter](https://github.com/Enntity/glitter)** — Minimal C++20/CUDA SM121 multi-model inference runtime with dynamic Sparkle plugins (`sparkscore`, `sparkqwen`, `drama3`, `flashhead`, `parakeet`, `ltx25`, `qwen_image`).
- **[SparkScore](https://github.com/Enntity/sparkscore)** — Typed, calibrated System One decisions (`d3-ultra` 27B NVFP4 + ViT) on one DGX Spark.
- **[SparkLive](https://github.com/Enntity/sparklive)** — Open-source real-time voice and 25 fps neural video avatar stack powered by Glitter.

## License

Apache License 2.0 ([LICENSE](LICENSE), [NOTICE](NOTICE)). Copyright 2026 Enntity Labs.
