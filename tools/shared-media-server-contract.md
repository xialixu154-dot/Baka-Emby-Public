# Baka local media share transport

This backend is a local, read-only HTTP/1.1 service over TLS 1.2+ on the selected private IPv4 group-owner address. It has no Internet dependency, discovery advertisement, public listener, port forwarding, proxy or cloud upload.

## Explicit start and pairing

- Android `AndroidSharedMediaTlsIdentity.generate()` creates a fresh ephemeral P-256 key pair (RSA-2048 compatibility fallback) and 24-hour self-signed X.509 end-entity server certificate using platform JCA. The exported key and certificate are verified before use, then preloaded in the one-use Dart TLS context. If the dedicated channel is missing, the same native generator is reached through the existing P2P control channel. No plaintext fallback. Private key material is never included in pairing or written to disk.
- `SharedMediaServer.start(host: InternetAddress(...), identity: ..., root: appDownloadDir, candidates: downloadShareCandidates(...))` binds exactly this RFC1918 address on an available high port, not any/all interfaces. Loopback is expressly test-only.
- Show `server.pairing.toShareString()` only to the authorized receiving device using an out-of-band pairing channel. It is sensitive JSON: `{"v":1,"host":"192.168.49.1","port":49152,"fingerprint":"<64 lowercase SHA256 hex>","token":"<43 base64url chars, 32 random bytes>"}`. No token in URL, logs, clipboard history, general discovery broadcasts, or files.
- The receiver should construct its SSL client with no ambient trusted roots and authorize only the exact host, port and SHA256 of the peer certificate DER. Do not use disabled certificate validation/unencrypted fallback.

## API v1

Every HTTP request requires `Authorization: Bearer <token>`; all endpoints have no query parameters. The service forbids credential-bearing upstream Media URLs, writes, directory listing, arbitrary file paths, and redirects.

- GET `/v1/library`: 200 JSON `{"version":1,"items":[{"id":"<22 base64url chars>","title":"影片","episode":"第 6 集","size":12345,"filename":"movie.mp4"}]}`. `episode` may be null, and `season` is optional integer. IDs change with each session. The list discloses only authenticated downloaded-media metadata. No path, source URL, source ID or credential is exposed.
- HEAD `/v1/media/<id>`: 200 with exact Content-Length and Accept-Ranges: bytes, no body; HEAD ignores Range per HTTP semantics.
- GET `/v1/media/<id>`: 200 full file, or single byte Range 206 with exact Content-Range/Content-Length. Suffix and open-ended byte ranges supported. Invalid, multi-range, reversed or unsatisfiable interval: 416 with Content-Range: bytes */SIZE. Streaming reads a single validated descriptor in <=128KiB chunks with backpressure; no whole-file buffering.
- Invalid or revoked token: 401. Wrong/unauthorized/obsolete path: 404. Unsupported method: 405. Busy: 503. All responses no-store.

Only existing final completed download records with app-owned paths, allowed video extensions, expected lengths and live authorization are shared. File checks disallow descended symlinks; Android system-level path aliases are resolved safely. This relies on the trusted app-owned directory (Dart does not expose O_NOFOLLOW/inode-specific checks); paths are revalidated immediately after descriptor opening. HLS is supported only where the downloader already remuxed to a single video file, not segmented manifests.

## Lifecycle

Stop calls `server.stop()` which marks the session revoked, closes connections and active file descriptors and clears entries. A restart generates fresh cert/pin/token/IDs; old pairing does not work. It must also stop when app-controlled Wi-Fi Direct link is torn down. This backend does not implement or claim Android foreground-service/background survival.

## Verification

`test/services/shared_media_server_test.dart` compiles the actual Android Java certificate-generator with host JCA using `tools/SharedMediaTlsIdentityFixture.java`. It starts a real pinned TLS server with synthetic files and tests wrong pin, plaintext rejection, auth, traversal, exact HEAD/Range, partial/symlink rejection, >48MiB streaming, stopped transfer and revocation. No real user media, source network or credentials are tested.


The identity compatibility regression compiles the actual Java generator on a host JDK, injects primary-provider failure to exercise real RSA, and uses the production Dart identity path with mocked MethodChannel responses and real pinned TLS control pairing. This does not exercise the physical Android device provider/MethodChannel. A device QR appearance proves control identity and bind success; until then use the allowlisted identity-primary/fallback codes. No second phone or movie is needed for this startup check.
