<!-- SPDX-License-Identifier: Apache-2.0 -->
# Working in TripleLindy

- Native CUDA inference kernels and Sparkle plugin changes belong in [Enntity/glitter](https://github.com/Enntity/glitter) (`sparkles/sparkscore/`, `sparkles/sparkqwen/`, `src/avatar_server.cpp`) and [Enntity/sparkscore](https://github.com/Enntity/sparkscore).
- This repository holds the native macOS desktop client (`Sources/TripleLindyApp/`), core Glitter/macOS engine (`Sources/TripleLindyCore/`), CLI (`Sources/triplelindy-cli/`), DGX Spark Glitter launcher/Compose stack (`spark/`), simulator and benchmark tools (`tools/`), and tests (`Tests/TripleLindyTests/`).
- Preserve Glitter's KV-cache invariants:
  - Keep `kv_bank: 0` pinned to `reasoning_effort: "off"` and `kv_bank: 1` pinned to `reasoning_effort: "low"`.
  - Keep conversation history text-only and place the live screenshot exclusively in the final user message so Slot 0 and Slot 1 prefix checkpoints hit.
  - Send transient screen frames to SparkScore with `"remember": false` so they do not churn the FP8 UMA pack store.
- Never commit model weights, `.glit` binaries, built `.app` bundles (`dist/`), API keys, hostnames, or raw local user paths.
- New files carry an `SPDX-License-Identifier: Apache-2.0` header.
- Before sending a change, run `swift test`, `bash -n spark/start-spark.sh tools/build-app.sh`, and `python3 -m py_compile tools/mock_glitter.py tools/bench_glitter.py`.
