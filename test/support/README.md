These certificates and the localhost private key are public test fixtures only.
They protect no service or user data. The localhost certificate includes DNS
localhost and IP 127.0.0.1; other-ca.pem is an unrelated trust anchor used to
verify that TLS clients reject untrusted servers.

`hpack-test-case/` is the HPACK conformance suite of the HTTP/2 Japan
Community (https://github.com/http2jp/hpack-test-case), and `llhttp/` the
request and response cases of llhttp (https://github.com/nodejs/llhttp), each
under its own LICENSE in its folder.
