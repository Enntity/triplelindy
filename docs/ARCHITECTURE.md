<!-- SPDX-License-Identifier: Apache-2.0 -->

# TripleLindy Architecture

TripleLindy pairs a native macOS client (Swift 5.9+/6, ScreenCaptureKit, AXUIElement, CGEvent, AppKit/SwiftUI) with one [Glitter](https://github.com/Enntity/glitter) inference process hosting `sparkscore` (`d3-ultra` 27B NVFP4 + ViT) and `q435b` (`Qwen4-35B-A3B` NVFP4/MXFP8 + DFlash2 + ViT).

## The Three-Board Loop

```text
macOS ScreenCaptureKit (32px-aligned JPEG, HUD excluded via sharingType=.none)
  + macOS AXUIElement interactive tree (0..1000 centers)
  + On-device SFSpeechRecognizer live partials
          │
          ▼
┌─────────────────────────────────────────────────────────────────────────┐
│ Board 1: SparkScore (`POST /v1/systemone`, d3-ultra 27B + ViT)          │
│  • Vision Watch (`images` + `remember: false`, 4 questions in 1 pass):  │
│      goal_achieved, action_took_effect, screen_blocker, next_route      │
│  • Early-Start (`priority: "pause"`): intent_ready while still speaking │
│  • Safety Gate (`knowledge` cached FP8 UMA pack, 3 questions in 1 pass):│
│      risk (safe/caution/destructive/forbidden), needs_confirm, aligned  │
└───────────────┬─────────────────────────────────────────┬───────────────┘
                │ next_route == act_fast                  │ next_route == act_careful
                ▼                                         ▼
┌─────────────────────────────────────┐   ┌─────────────────────────────────────┐
│ Board 2: Q435B Bank 0               │   │ Board 3: Q435B Bank 1               │
│  • `kv_bank: 0`                     │   │  • `kv_bank: 1`                     │
│  • `reasoning_effort: "off"`        │   │  • `reasoning_effort: "low"`        │
│  • Pre-warmed via `/v1/chat/warm`   │   │  • Escalation & recovery only       │
│  • Slot 0 (sys+tools) + Slot 1 hit  │   │  • Never evicts Bank 0 prefix cache │
└───────────────┬─────────────────────┘   └───────────────┬─────────────────────┘
                └────────────────────┬────────────────────┘
                                     ▼
               Streamed OpenAI SSE tool_calls -> Local hard-stop
               + SparkScore Safety Gate -> Click ripple / Annotation
               + CGEvent (tagged 0x544C494E44590001)
```

## Glitter-Specific Engineering Details

### 1. Slot 0 and Slot 1 Prefix Caching (`qwen4_chat.cpp`)

In `glitter/sparkles/sparkqwen/qwen4_chat.cpp`, Glitter places two automatic prefix checkpoints:
- **Slot 0:** right after the system prompt and `<tools>` schema block.
- **Slot 1:** right before the first message containing an image (`msg_has_image`).

TripleLindy matches this layout in `SystemPrompts.buildQ435bMessages`:
- Message 0 is an immutable system prompt paired with an immutable 17-tool schema array (`SystemPrompts.q435bTools`), pre-warmed at launch via `POST /v1/chat/warm`.
- Messages `1..<N` hold text-only turns: the user's goal, compact assistant `tool_calls`, and compact `tool` execution results. Historical screenshots are never retained in earlier turns.
- Only the final user message carries the live screenshot (`image_url`), the live AX element summary, and the latest SparkScore assessment.

Every step reuses Slot 0 and Slot 1 KV state and only encodes/prefills the single live frame at the tail.

### 2. Zero-Thrash KV Bank Separation

`qwen4_chat.cpp` prepends `"Reasoning effort is set to <eff>."` as the leading system segment. Flipping `reasoning_effort` from `"off"` to `"low"` on one bank invalidates token 0 of the prefix cache. TripleLindy routes:
- `reasoning_effort: "off"` (`skip_thinking: true`) exclusively to `kv_bank: 0` (`x-sparklive-bank: 0`),
- `reasoning_effort: "low"` exclusively to `kv_bank: 1` (`x-sparklive-bank: 1`).

### 3. SparkScore Pack Hygiene (`remember: false` vs `knowledge`)

- **Live screen frames** are sent to `POST /v1/systemone` with `"remember": false` so transient desktop frames never evict reusable entries from Glitter's FP8 UMA pack store.
- **Safety policy rules** (`SafetyPolicy.defaultKnowledgePack` + optional user appendix) are sent in `"knowledge"`. Glitter builds the FP8 Knowledge Pack once on the first gated action and reports `"pack": "held"` on every subsequent safety check.

### 4. Instant Human Takeover

`MacActuator` stamps every synthetic mouse and keyboard `CGEvent` with `eventSourceUserData = 0x544C494E44590001`. `TakeoverMonitor` listens via a read-only `CGEventTap`, ignores events carrying that tag (plus a 700 ms startup grace window so releasing the Submit click never false-trips), and triggers immediate cancellation if a physical mouse move exceeds `takeoverMouseThresholdPx` (default `180 px`), a physical mouse click occurs, or `Escape` is pressed. Cancelling the Swift `Task` closes the SSE HTTP socket immediately, tripping Glitter's `is_client_disconnected(fd)` check within one decode step, and sends `POST /v1/chat/interrupt` for any background bank.

### 5. Coordinate Precision & Dual-Scale Capture

Both Qwen4-VL and `d3-ultra` ViT use `patch_size = 16` and `spatial_merge_size = 2` (effective 32-pixel tiles). `MacScreenCapture` maintains a persistent 20 fps `420f` NV12 `SCStream` zero-copy IOSurface ring slot (`4.4 µs` Plane-0 `LumaGrid` visual-change detection for event-driven post-action settle) and runs two parallel Metal `CIContext` encoders (`1.96 ms` p50 combined on M2 Max) to emit dual-scale frames simultaneously:
- **Action frame (`1024×640` = `640` ViT tokens, default; `1280×800` on Bank 1 careful turns):** hits `1/1000` normalized accuracy on 24-pixel targets while saving `~97 ms` per step vs `1280×800`.
- **Watch frame (`512×320` = `160` ViT tokens, default):** cuts SparkScore Vision Watch from `463–497 ms` (`1280×800`) to `140–146 ms` (`3.3×` faster) with identical state/blocker classification.

### 6. Compact 1-Line Reflex Protocol (`useCompactReflexProtocol`)

Qwen4's XML `<tool_call><function=...><parameter=...>` wrapper consumes `39–56` completion tokens (`380–573 ms` decode) even for a two-integer click. On Bank 0 (`reasoning_effort: "off"`), TripleLindy switches to a 1-line reflex grammar (`click(919,79)`, `open("Safari")`, `key("cmd+l")`, `scroll(x,y,dy)`, `type("...",1)`, `done("...")`) parsed by `SystemPrompts.parseCompactActions`, shrinking output to `5–10` tokens (`21.5–84.6 ms` decode, `7×–20×` faster) and Bank 0 cold Slot-0 warm from `762 ms` to `148 ms`. Bank 1 escalation retains full structured tool calling.

### 7. Co-Located Binary WebSocket Hub & Multi-Client KV-Bank Pinning (`hub/triplelindy_hub.py`)

Because Glitter's HTTP server uses `Connection: close` and expects Base64 data URLs inside JSON bodies, direct remote Mac-to-Spark calls incur 2 TCP handshakes + 2 RTTs + 33% Base64 expansion per step. Running `triplelindy-hub` (`:8792`, `/ws/dive`) on the Spark alongside Glitter (`127.0.0.1:8791`) provides:
- **Pipelined zero-Base64 binary frame ingest (`0x01`, `flags = 0x01` `NO_ACK`):** Mac streams raw dual-scale JPEG bytes immediately followed by the JSON `step` command over one persistent `TCP_NODELAY` WebSocket (`-25.1%` wire bytes, `-56 ms` p50 / `-162 ms` p95 over `14.5 ms` RTT).
- **Single-RTT coalesced step execution:** Hub runs SparkScore Watch (`remember: false`) + Q435B SSE over `<0.2 ms` localhost loopback, short-circuiting immediately on goal completion or auth/CAPTCHA blockers before touching Q435B, and pre-building payloads outside the GPU lock.
- **Zero-eviction 1–3 client KV-bank pinning (`BankLeasePool` + `FairGpuArbiter`):**
  - 1 client: Bank 0 reflex (`off`) + Bank 1 escalation (`low`).
  - 2 clients: Client A -> Bank 0, Client B -> Bank 1, shared Bank 2 escalation.
  - 3 clients: Clients A/B/C -> Banks `0, 1, 2` (reflex only, zero cross-client prefix thrash).
  - 4+ clients: rejected at smooth-UX cap (`AT_UX_CAPACITY`) unless `--allow-overflow` is explicitly enabled, with GPU-owner-scoped cancellation so one client's takeover never interrupts another client's active generation.

### 8. Roofline Reliability Primitives (Zero External Runtime Bloat)

All reliability upgrades stay inside native Swift (`TripleLindyCore`) with zero Python/Playwright/FastAPI target middleware:
- **State-Bound Input Freshness Guard (`WindowStateToken`, `~0.05 ms`):** Captures `(frontmostPID, frontmostWindowBounds, luma)` alongside each frame and re-checks immediately before dispatching a coordinate- or focus-sensitive `CGEvent`. If another app stole focus, the window shifted (`> 48 pt`), or screen luma jumped (`>= 0.09`) mid-inference, the stale action is aborted before firing and a fresh frame is captured in `<2 ms`.
- **Foveated Active-Window Capture + On-Demand Retina `zoom(x, y, w, h)` (`~2 ms` Metal GPU):** Uses `SCStreamConfiguration.sourceRect` with `preservesAspectRatio = false` (zero letterboxing) to lock stably onto the active window (`896px` Fovea on wide/ultrawide displays) or sample true 2× Retina backing pixels of a tight sub-region via `zoom()`, mapping coordinates back to global display points pixel-exact.
- **Evidence-Backed `done()` Assessor on Resident SparkScore (`0 ms` acting, `~140 ms` once on lookup answers):** Before finalizing `done(summary)` on lookup/price/status goals (or numeric claims), runs one `sparkscore` vision pass (`supported_by_screen`, `goal_answered`) against the full-res action frame; ungrounded or hallucinated summaries are rejected and escalated to Bank 1 (`reasoning_effort: "low"`).
- **Chromium AX Re-Walk, Direct Swift CDP Bridge & SparkScore-Gated `run_in_terminal`:** Enables `AXEnhancedUserInterface` once per Chromium/Electron PID before BFS walking (`maxDepth = 9`, `20 ms` cap), opportunistically probes `127.0.0.1:9222` over native `URLSessionWebSocketTask` (`~3–6 ms` when active, `0.00 ms` during 10 s negative-cache miss) for exact tab URL/DOM text and in-place tab navigation, and exposes `run_in_terminal` (local dangerous-command hard-stops + mandatory SparkScore Knowledge Pack gating) for single-step CLI workflows.
