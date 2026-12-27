# Security & Privacy Policy

## Local-Only Processing Boundary

PureSnip is designed to run completely locally on macOS:
- Zero network calls, telemetry SDKs, analytics, or cloud uploads.
- Screenshots and scrolling buffers stay in local memory until you explicitly choose **Copy** or **Save**.
- **Important boundary**: Once you paste a screenshot into a third-party app (e.g., messaging apps, editors, browsers) or if macOS **Universal Clipboard / iCloud** syncs your system clipboard across devices, handling of that data is governed by macOS and those receiving apps—outside PureSnip's local boundary.

## Redaction Safety Guarantees

- PureSnip provides both pixelated mosaic and **solid opaque redaction** (`AnnotationItem.Kind.redaction`).
- For sensitive credentials, tokens, or numeric identifiers, prefer **solid opaque redaction** over pixelation.
- `AnnotationRenderer.render` throws on any rendering or redaction error and aborts export rather than falling back to unredacted source pixels.

## Reporting a Vulnerability

If you discover a security or privacy vulnerability (such as redaction bypass, unsafe file overwrite, or unintended capture leakage):

1. **Do NOT open a public issue with exploit details or real sensitive captures.**
2. Report it privately via GitHub Security Advisories on the repository (or contact the maintainer directly).
3. Include minimal reproduction steps using **synthetic/fictional data only**—never attach private chat screenshots, window titles, personal home paths, credentials, or real system logs.
