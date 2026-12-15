<!-- SPDX-License-Identifier: Apache-2.0 -->
# Security

Please report vulnerabilities privately through GitHub's "Report a vulnerability" (Security tab) rather than in a public issue.

## Operational guidance

- **Glitter network exposure:** `glitter serve-presence` has no built-in authentication. Do not expose port `8791` to the public internet; keep it on a trusted LAN/Tailscale interface, bind `TRIPLELINDY_BIND=127.0.0.1` and forward over SSH, or place an authenticated TLS proxy in front.
- **macOS desktop control:** TripleLindy uses standard macOS Screen Recording and Accessibility permissions. It tags all synthetic `CGEvent` input so physical mouse movement, clicks, or `Escape` immediately abort an active run, and pauses on Keychain/SecurityAgent prompts, CAPTCHAs, and high-risk actions flagged by local rules or SparkScore.
- **Sensitive fields:** `MacAccessibilityInspector` masks `AXSecureTextField` values as `[password]` before constructing prompts.
