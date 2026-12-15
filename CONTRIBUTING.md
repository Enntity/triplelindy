<!-- SPDX-License-Identifier: Apache-2.0 -->
# Contributing

Issues and pull requests are welcome. Read [AGENTS.md](AGENTS.md) first: it is short and applies to people too.

- **macOS client, agent loop, CLI, Spark deploy scripts, tools, docs:** open a pull request here. Run `swift test` and the script checks in `.github/workflows/checks.yml` before submitting.
- **Glitter runtime and Sparkle plugins (`sparkscore`, `sparkqwen`):** live in [Enntity/glitter](https://github.com/Enntity/glitter) and [Enntity/sparkscore](https://github.com/Enntity/sparkscore).
- **Banners (`docs/assets/`):** edit `docs/assets/cards.html` and re-render with `uv run --with playwright --with pillow python3 docs/assets/render_cards.py`.

By contributing you agree that your contribution is licensed under Apache-2.0.
