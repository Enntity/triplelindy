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
- Message 0 is an immutable system prompt paired with an immutable 14-tool schema array (`SystemPrompts.q435bTools`), pre-warmed at launch via `POST /v1/chat/warm`.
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

`MacActuator` stamps every synthetic mouse and keyboard `CGEvent` with `eventSourceUserData = 0x544C494E44590001`. `TakeoverMonitor` listens via a read-only `CGEventTap`, ignores events carrying that tag, and triggers immediate cancellation if a physical mouse move exceeds `takeoverMouseThresholdPx` (default `42 px`), a physical mouse click occurs, or `Escape` is pressed. Cancelling the Swift `Task` closes the SSE HTTP socket immediately, tripping Glitter's `is_client_disconnected(fd)` check within one decode step, and sends `POST /v1/chat/interrupt` for any background bank.

### 5. Coordinate Precision

Both Qwen4-VL and `d3-ultra` ViT use `patch_size = 16` and `spatial_merge_size = 2` (effective 32-pixel tiles). `CoordinateMapper.alignedCaptureSize` resizes the captured display to exact multiples of 32 (default max width `1280`, e.g. `1280×800` = `1000` merged vision tokens) and maps Qwen4's normalized `0..1000` grid directly onto macOS logical display coordinates alongside `AXUIElement` centers.
