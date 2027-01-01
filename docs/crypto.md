# Vein cryptography and threat model

Vein is a Blood testbed, not a production proxy. Blood's cryptography and TLS are
early, pre-alpha and unaudited; they must not be the only security boundary.

## Threat model

Assume a network attacker who can observe, drop, replay and modify packets. At
rest, assume an attacker who can read process memory or a core dump after a
crash. Vein tries to protect:

- confidentiality and integrity of proxied application bytes;
- authentication of upstream proxies and TLS servers;
- key and nonce uniqueness for every AEAD message;
- replay and stale-response rejection where the protocol defines it;
- prompt zeroization of long-lived key material.

Not protected: endpoint compromise, traffic-analysis resistance beyond the
protocol's existing padding, malicious configuration, or a compromised Blood
runtime/library.

## Primitive inventory

| Path | Construction | Status |
|---|---|---|
| Shadowsocks 2022 | BLAKE3 session subkey, AEAD, salt | preferred PSK transport |
| Shadowsocks AEAD-1 | EVP_BytesToKey(MD5) + HKDF-SHA1 | legacy compatibility only |
| Trojan auth | hex(SHA-224(password)) | protocol compatibility; security comes from TLS |
| VLESS v0 | no encryption | **plaintext unless carried inside TLS** |
| TLS | Blood TLS 1.3 in-process for proxy outbounds (Server SlotMap), blocking DoT/DoH client, and a probe bridge child; X25519/P-256 only | early, unaudited, no hybrid PQ |
| AEAD | AES-GCM / ChaCha20-Poly1305 | standard, nonce discipline matters |
| Random | `std.sys.Random` | treated as a CSPRNG; failures must fail closed |

## Research-aligned rules

### 1. Post-quantum migration must be hybrid and vetted

The deployment direction is hybrid key establishment in TLS 1.3, for example
X25519 + ML-KEM-768 (see IETF `draft-ietf-tls-ecdhe-mlkem` / the older
`X25519MLKEM768` code point and NIST FIPS 203). This hedges against
"harvest now, decrypt later" without abandoning classical security.

Blood TLS currently offers only X25519 and P-256. Vein therefore **does not
claim post-quantum security**. Do not implement ML-KEM, a KEM combiner, or a
custom TLS extension in this repository. The correct path is an audited TLS
implementation (Blood TLS once it supports hybrid groups, or a vetted FFI to
OpenSSL 3.5+/liboqs) plus interop and negative tests. Design config/versioning
so the group set can change without changing the proxy protocol.

### 2. AEAD discipline

- Never reuse an AEAD nonce with the same key. Shadowsocks uses a per-direction
  counter; TLS derives fresh traffic keys per epoch.
- Do not invent an AEAD mode or a "key-committing GCM". If key commitment is
  required, use a reviewed construction/library.
- Prefer 256-bit keys for new configurations; keep 128-bit compatibility only
  where the protocol requires it.
- SS2022 is preferred over AEAD-1: it uses BLAKE3 key derivation and a modern
  salt/replay design. AEAD-1 remains for interoperability and is warned about at
  startup.

### 3. Keys, memory and timing

- Long-lived master keys and subkeys are volatile-zeroed with
  `std.mem.volatile_zero` when a stream closes (`SsStream.wipe`), and SS2022
  UDP PSKs / XChaCha20 subkeys are held in Blood's linear
  `std.crypto.Secret<[u8; 32]>` so the compiler enforces `Secret.wipe` on every
  exit path and redacts `Show` output.
- Secret comparisons use constant-time equality (`ct_eq`).
- Do not log passwords, PSKs, UUIDs used as secrets, or raw headers containing
  credentials.
- Core dumps are disabled on startup via `prctl(PR_SET_DUMPABLE, 0)` for both
  the main engine and `--tls-bridge` children (`src/hardening.blood`).
- Config/outbound secret fields (`api_secret`, `pass`, `uuid`) are scrubbed on
  shutdown and hot-reload (`wipe_config_secrets` / `wipe_outbound_secrets`),
  though immutable `str` backing allocations are not yet guaranteed to be
  zeroed in place; keep config files mode 0600.

### 4. Replay and timestamps

- SS2022 responses carry a timestamp and the request salt. Vein checks both the
  echoed salt and a +/-300 s window around the request time.
- A future Shadowsocks server must keep a salt replay cache; the client-side
  timestamp check does not replace it.
- TLS 1.3 record replay is handled by the TLS stack; do not reimplement it.

### 5. Traffic analysis

SS2022 request padding is randomized to 0..63 bytes in `SsStream.create` to
reduce trivial length signatures. TLS and proxy framing still leak
length/timing; larger padding and length hiding remain research features with
compatibility and performance costs and should be measured before enabling.

## Known gaps

- VLESS is plaintext unless `tls: true` is configured; plaintext VLESS warns at startup.
- Trojan CONNECT uses native TLS. Trojan/VLESS UDP-over-TCP relay still uses
  the TLS bridge.
- Proxy TLS handshakes and streams are linear values in a Server-level
  `std.SlotMap`; no per-connection child process is used. TLS URL health probes
  still spawn a short-lived bridge child (Linux `/proc/self/exe`) because the
  probe state machine does not carry linear TLS state; that child is a same-user
  process, not a sandbox, and exits when its control socket closes.
- URL health probes for Trojan and VLESS-TLS run through the TLS bridge and
  exercise the proxy protocol; bare periodic probes without a URL still only
  perform a plain TCP connect and do not verify TLS.
- TLS certificate pinning / skipping verification are not supported; native TLS
  and the probe bridge verify certificates via the system trust store or an
  explicit `ca` PEM.
- DoT/DoH DNS exchanges run synchronously on the DNS path with a deadline; they
  support HTTP/1.1 POST only and use the same Blood TLS trust configuration.
- No hybrid post-quantum group, no TLS pinning/REALITY, no mux.
- No SS server, so no server-side replay cache.
- Config secret zeroization is incomplete (core dumps are disabled via
  `prctl(PR_SET_DUMPABLE, 0)` on Linux).
- Blood TLS is unaudited; certificate validation depends on system roots or an
  explicit CA file.

## Change policy

1. Prefer vetted primitives and libraries over new code.
2. Any new protocol must define: key derivation with domain separation, nonce
   construction, replay rules, length limits, failure behavior and zeroization.
3. Add test vectors and negative tests (tamper, replay, stale timestamp).
4. Do not market the project as PQ-safe or production-safe until the TLS stack
   is audited and hybrid groups are interoperable.
