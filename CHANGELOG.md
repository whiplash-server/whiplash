# Changelog

## 1.2.0 - 2026-12-20

### Fixed

- A WebSocket conversation with an open function no longer kills its own HTTP/1 connection when it ends. The pusher is unlinked before it is stopped, so no supervisor report is logged each time a client closes.

## 1.1.0 - 2026-12-08

- Use the standard library for file metadata and small-file reads on cache misses.
- Reuse the standard library for WebSocket handshake hashing and base64, and for QUIC and TLS HMACs, hashes, and random bytes.
- Document Porch, Ushers, and Hiccup middleware and verify that it works over a real Socklet connection.
- Require `pooka_stdlib` 0.5.0 or later within 0.x.

## 1.0.0

- Initial release.
