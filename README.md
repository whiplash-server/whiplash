<p align="center">
  <img src="assets/whiplash.png" alt="The Whiplash cat, in goggles and a purple scarf" width="280" />
</p>

# whiplash

[![Package Version](https://img.shields.io/hexpm/v/whiplash?style=for-the-badge&color=75618E)](https://hex.pm/packages/whiplash)
[![Hex Docs](https://img.shields.io/website?url=https%3A%2F%2Fwhiplash.hexdocs.pm%2F&style=for-the-badge&label=hex&up_message=docs&up_color=FF891F&down_message=not%20found&down_color=lightgrey)](https://whiplash.hexdocs.pm/)
[![Tests](https://img.shields.io/github/actions/workflow/status/whiplash-server/whiplash/test.yml?style=for-the-badge&label=tests)](https://github.com/whiplash-server/whiplash/actions/workflows/test.yml)

An HTTP/1.1, HTTP/2, HTTP/3 and WebSocket server for Pooka, on Pooka OTP.

## Installation

```sh
pooka add whiplash
pooka add pooka_http
pooka add pooka_otp
```

## Example

```pooka
module main

import pooka/http
import pooka/otp
import whiplash

handle(request: http.Request) -> http.Response {
  match request.segments() {
    [] -> http.text(200, "Hello, Joe!")
    _ -> http.text(404, "Not found")
  }
}

main() {
  let assert Ok(_) = whiplash.start(whiplash.options(8080), handle)
  otp.sleep_forever()
}
```

One port speaks HTTP/1.1 and HTTP/2. With a certificate, `whiplash.start_tls` adds TLS and HTTP/3 on the same port number. Streaming, server-sent events, files, uploads and WebSockets work on every protocol, and the protocol modules (HTTP/1, HPACK, HTTP/2, QUIC, QPACK, HTTP/3, WebSocket) are sans-IO and usable on their own.

See the [guides and API documentation](https://whiplash.hexdocs.pm/) for the rest.

## Licence

Licensed under the [Apache License, Version 2.0](LICENSE).
