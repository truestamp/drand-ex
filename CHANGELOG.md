# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `Drand.Client`: a client for one chain, rooted in pinned chain info or a
  pinned chain hash, reading from relays in order with failover.
- `Drand.get/2`, `Drand.latest/2` (with an optional `:max_lag` freshness
  check), `Drand.info/1`, `Drand.verify/2`, `Drand.round_at/2` and
  `Drand.round_time/2`.
- `Drand.Watcher`: round-aligned watching, as messages or as a `Stream`.
- `Drand.Verify`: BLS verification of single rounds and of chained runs, for
  the `pedersen-bls-chained`, `pedersen-bls-unchained`, `bls-unchained-on-g1`
  and `bls-unchained-g1-rfc9380` schemes, through a Rust NIF over `blst`.
- `Drand.ChainInfo` and `Drand.Beacon`, parsing both v1 and v2 relay JSON and
  checking chain hashes and randomness.
- `Drand.Chains`: pinned mainnet and testnet chains and relays.
- `Drand.Transport` behaviour, with `Drand.HTTP` over `Req` as the default.
- Conformance tests against drand's Go and JavaScript test vectors and against
  live mainnet and testnet captures; property tests; opt-in live tests.
- Test vectors from a sweep of every public relay over each API version it
  serves (`test/vectors/sweep`): every chain, rounds 1 to 3, 1000, 1,000,000,
  random historic rounds and a consecutive run, in both API shapes, plus each
  relay's real answers to edge-case requests. `test/vectors/SHA256SUMS` is
  checked by the suite.
- Tests that every single-bit change to a captured round fails verification,
  and that keys and signatures verify only in their canonical compressed
  encoding, checked against an independent point decoder; property tests over
  arbitrary JSON, relay URLs, client options and transport behaviour; and
  performance checks, including that oversized input is refused before
  anything is hashed.
- `mix test.live` covers every relay in `Drand.Chains`, every supported chain
  and both API versions where served. `DRAND_LIVE_SKIP` reports a relay known
  to be down as skipped.
- Benchmarks under `bench/`, run with `mix run` (Benchee, a dev-only
  dependency): `verify.exs` (each scheme, the NIF against the full path, the
  cost of rejecting bad rounds, chained runs), `pipeline.exs` (parsing, a
  whole `Drand.get/2` in memory and over HTTP, failover past each kind of
  failed relay), `throughput.exs` (scaling with concurrent callers) and
  `live.exs` (a polite latency check of each public relay).
- `bench/burn_in.exs`: minutes of concurrent verification, fetching through
  hostile relays on localhost and watcher churn, checking that every result
  matches its input and that memory, RSS, processes, sockets, ETS tables and
  atoms return to their baseline. Runs weekly in CI for three minutes.
- `Drand.get/3` takes a `:now` option, for its future-round check.
- `Drand.Chains.by_hash/1`, `Drand.Scheme.signature_size/1` and
  `Drand.Scheme.public_key_size/1`.
- `Drand.HTTP` options `:max_body_bytes` (default 65_536) and `:timeout`
  (default 10_000 ms), passed in the client's `:transport_opts`.
- `Drand.Watcher.child_spec/1`, for running a watcher under a supervisor. It
  requires `:subscriber` and is `restart: :transient`.
- `Drand.Watcher` accepts a registered name as `:subscriber`. The name is
  looked up when the watcher starts, and `start_link/1` returns `:ignore` if
  nothing is registered under it.

- Precompiled NIFs, through `rustler_precompiled`: a Hex release downloads
  the NIF for its platform from the GitHub release and checks it against
  checksums in the package, so no Rust is needed on macOS (arm64, x86_64),
  Linux glibc and musl (x86_64, aarch64), 32-bit ARM, RISC-V 64 and Windows.
  `DRAND_BUILD=1`, or a GitHub or path dependency, builds from source.
  `.github/workflows/release.yml` builds every target and installs each
  native one into a fresh app without Rust before a draft release is made;
  `RELEASING.md` describes the release, `SECURITY.md` how to report a
  vulnerability.
- CI runs the test suite on macOS (Apple silicon), Linux arm64 and Windows.

### Changed

- `:req` is an optional dependency, and `Drand.HTTP` is compiled only when
  `Req` is present. An app that only verifies rounds pulls in no HTTP client;
  one that fetches with the default transport adds `{:req, "~> 0.7"}`.
- `:rustler` is an optional dependency. To build the NIF from source as a
  dependent (a GitHub or path dependency, or `DRAND_BUILD=1`), add
  `{:rustler, "~> 0.38.0", runtime: false}` to your own deps.

- The NIF builds `blst` with its `portable` feature. A NIF compiled on an
  x86_64 machine with ADX (most CI runners and Docker builders) used to
  contain only ADX code and crashed the whole node with SIGILL on a CPU or VM
  without it; it now picks the code path at run time.
- The NIF builds `blst` with its `no-threads` feature, so each verification
  runs on the calling dirty CPU scheduler thread instead of a thread pool
  that `blst` started inside the BEAM.
- A signature at infinity or outside its subgroup is reported as
  `:bad_signature`, not `:verification_failed`.
- `Drand.Client.new/1` with the chain hash of a chain in `Drand.Chains` uses
  the pinned info and makes no request, so it no longer fails when the relays
  are unreachable.
- `Drand.Client.new/1` refuses a chain whose scheme this library cannot
  verify, such as `evmnet`, with `{:error, {:unsupported_scheme, id}}`. It
  used to build a client that contacted every relay on every call and could
  never return a round. With `:chain_hash`, each relay's info is checked on
  its own, and this error is returned only when every relay names the same
  unsupported scheme. `Drand.get/3` and `Drand.latest/2` check the scheme
  before contacting any relay.
- `Drand.get/3` returns `{:error, {:invalid_round, round}}` for a round that
  is not an integer in `1..2^64-1`, including 0, instead of raising
  `FunctionClauseError`, and `{:error, {:future_round, round,
  latest_possible}}` for a round past the round after the one the clock gives
  for 30 seconds from now, without contacting a relay. The error used to
  depend on which relay answered (425, 404, 400 or 502).
- `Drand.latest/2` returns `{:error, {:invalid_option, {name, value}}}` for an
  unknown option, a `:max_lag` that is not a non-negative integer, or a `:now`
  that is not a `DateTime`, instead of raising or, for a misspelt option,
  silently skipping the freshness check. With `:max_lag`, a relay whose round
  is past the latest possible one is skipped with `{:future_round, ...}`.
- `Drand.round_time/2` returns `{:ok, time}`, and `{:error, {:invalid_round,
  round}}` or `{:error, :out_of_range}` (a time after the year 9999) instead
  of raising. `Drand.round_at/2` and `Drand.round_time/2` raise
  `ArgumentError` with a clear message for chain info whose timing is out of
  range, which only a hand-built struct can have.
- `Drand.Verify.verify/2` checks sizes before hashing or calling the NIF: the
  public key and signature must be compressed points of the scheme's groups,
  and a chained beacon's `previous_signature` must be a signature of the
  scheme, or on round 1 the chain's 32-byte genesis seed. New reasons:
  `:invalid_round` and `:bad_previous_signature`. A beacon with any term in
  any field gives an error instead of raising, and `Drand.Scheme.fetch/1`
  returns `{:error, {:unsupported_scheme, term}}` for a term that is not a
  string.
- `Drand.Relay.new/1` refuses a URL with no host, or with credentials, a
  query or a fragment, and parses with `URI.new/1`, which also refuses
  whitespace and control characters. In the error, everything from `//` up
  to the last `@` is replaced by `[redacted]`, so credentials are hidden
  even when a password holding `/`, `?` or `#` makes the URL unparsable.
  Pass credentials through the transport instead.
- `Drand.HTTP` no longer follows redirects: a relay answering 3xx fails with
  `{:http_status, status}` and the next relay is tried. None of the public
  relays redirects over https. Pass `req_options: [redirect: true,
  max_redirects: 2]` to follow them, for example for
  `http://drand.cloudflare.com`.
- `Drand.HTTP` always decodes the body itself, so a body that is not a JSON
  object is `:invalid_json` whatever its content type; with a JSON content
  type it used to be `{:transport, %Jason.DecodeError{}}`. The `Req` options
  `:into`, `:raw`, `:compressed` and `:decode_body` in `req_options` are
  overridden, and `:decoders` has no effect.
- `Drand.HTTP` returns `{:error, {:invalid_option, {name, value}}}` for a
  `:max_body_bytes` or `:timeout` that is not a positive integer, and
  `{:error, {:invalid_option, :req_options}}` (without the value, which may
  hold credentials) when `:req_options` is not a keyword list.
- `Drand.HTTP` defaults to `receive_timeout: 5_000` and no longer sets
  `connect_options` (Finch's connect timeout is the same 5 seconds), so
  `req_options: [finch: MyFinch]` works instead of raising, and a caller's
  `connect_options` no longer drop a default.
- A transport that raises, throws, exits or returns anything other than
  `{:ok, map}` or `{:error, reason}` fails only the relay it was called for,
  recorded as `{:transport_raised, exception}`, `{:transport_raised, {kind,
  value}}` or `{:invalid_transport_result, value}`; the call used to crash,
  and with it a `Drand.Watcher`. A failure while parsing or verifying one
  relay's answer is recorded for that relay as `{:raised, ...}`. Each relay's reason in
  `{:all_relays_failed, ...}` is bounded in size: one over 1 KiB becomes
  `{:truncated, description}`.
- `inspect/2` of a `Drand.Client` leaves out `:transport_opts`, and a
  `Drand.Watcher` leaves its client's transport options out of
  `:sys.get_status/1` and crash reports, since they may hold credentials.
- `Drand.Watcher.start_link/1` checks every option in the calling process
  before starting the watcher, and raises `ArgumentError` for an unknown
  option or a bad value: `:every` outside `1..2^32-1`, a `:delay` that is not
  a non-negative integer, a `:retry` below 100 ms, a `:subscriber` that is not
  a pid or a name, or a
  `:client` that is not a `Drand.Client`. These used to crash the new
  process, and with it the caller, or were ignored. `init/1` runs the same
  checks, so `GenServer.start/3` on the module returns
  `{:error, {:invalid_option, {name, value}}}`. `Drand.Watcher.stream/2`
  checks its options when the stream is built, and refuses `:subscriber`,
  `:client` and `GenServer` options.
- `Drand.Watcher.start_link/1` returns `{:error, {:unsupported_scheme, id}}`
  for a client whose scheme cannot be verified; `Drand.Watcher.stream/2` raises `ArgumentError` for it. A watcher on such a
  chain used to contact every relay for every round, forever.
- `Drand.Watcher` no longer takes a `:fetch` function. Every round it
  delivers is fetched and verified by `Drand.get/3`; route its requests
  elsewhere with a `Drand.Transport`. It also ignores unexpected messages,
  which used to crash the watcher and, through the link, its caller.
- A `Drand.Watcher` never delivers a round it has passed. After a timer that
  fired late (the machine slept, or the scheduler stalled) it fetches the
  newest round instead of the one it had planned, and after a fetch that
  returned after the next round was due it fetches that round instead of
  skipping it. With a `:delay` longer than the period it used to deliver
  every other round. Rounds stay in increasing order when the wall clock
  steps backwards or forwards.
- A `Drand.Watcher` works out round times in integer milliseconds and caps
  each timer at 10 seconds, so any `:every` up to 2^32-1 and any round
  number work; a round time past the year 9999 used to crash it. The cap
  also means a watcher notices within 10 seconds that the machine has woken
  from sleep.
- A `Drand.Watcher` stops with reason `:normal` when its subscriber has
  exited, and a supervised one is then not restarted. Under a supervisor it
  used to send every round to the supervisor, or, with a subscriber pid,
  restart in a loop that stopped the supervisor at once.
- `Drand.Watcher.stream/2` runs its watcher unlinked: the watcher monitors
  the consumer and stops when it exits, and the consumer monitors the
  watcher. If the watcher exits, the stream halts (after a normal stop) or
  exits the consumer with `{:watcher_down, reason}`, whether or not the
  consumer traps exits; it used to wait forever. Halting the stream kills the
  watcher instead of waiting for a fetch in progress, and leaves no message
  behind. A stream that is abandoned without halting stops its watcher once
  1_000 of the watcher's messages are unread; other messages in the
  consumer's mailbox do not count.
- Requires `req` 0.7 or later. `rustler` is constrained to `~> 0.37.1 or
  ~> 0.38.0`, the versions tested with the NIF's crate.

### Fixed

- `Drand.Relay.new/1`, and so `Drand.Client.new/1`, returns
  `{:error, {:invalid_relay, _}}` for a relay URL that is not valid UTF-8,
  instead of raising `FunctionClauseError`.

### Security

- `Drand.HTTP` bounds what a relay can make it do. It reads a body only up to
  `:max_body_bytes` and returns `{:error, :body_too_large}` past it; it used
  to read any body into memory whole. It never asks for or undoes
  compression, whatever `req_options` say, so a small compressed body cannot
  expand into gigabytes. Each request must finish within `:timeout` from DNS
  to the last byte; a relay sending a byte every few seconds used to hold a
  call, and with it failover and a `Drand.Watcher`, indefinitely. Each
  request runs in its own process, which is not linked to the caller (so a
  caller that traps exits gets no exit message) and whose memory, binaries
  included, is capped at four times `:max_body_bytes` plus 32 MiB. That
  bounds the headers too, including those of interim (1xx) responses, which
  Finch keeps for the whole request: a relay that passes the cap, for example
  with an endless stream of 1xx responses with large headers, gets
  `{:error, :response_too_large}` at once. Redirects are no longer followed
  across hosts, to plain http or to internal addresses. An exception, throw
  or exit inside `Req` is returned as `{:transport, reason}` instead of
  crashing the caller.
- `{:req, "~> 0.5"}` allowed Req 0.5.x and 0.6.0, which decompress response
  bodies by default.
- Public keys and signatures are accepted only in their canonical compressed
  encoding: 48 bytes for a G1 point and 96 bytes for a G2 point. `blst` also
  decodes the uncompressed form of the same point, which verified but hashed
  to a different randomness, so a relay could serve a genuine round with a
  randomness that drand never produced. Such input now gives
  `:bad_signature` or `:bad_public_key`.
- Rounds are bounded to drand's unsigned 64-bit range everywhere: in
  `Drand.Beacon.from_map/1`, in `Drand.Scheme.message/3` (so structs built by
  callers are covered too), in `Drand.get/3` and in relay URLs. A round past
  2^64-1 used to be signed as its value modulo 2^64, so a relay could serve
  an old round's signature under a huge round number and `Drand.latest/2`
  accepted it as fresh, whatever `:max_lag` was.
- `Drand.ChainInfo.check_hash/1`, and so `from_map/1` and
  `Drand.Client.new/1`, check that every field fits the chain hash before
  comparing it: `period` in `1..2^32-1`, `genesis_time` a signed 64-bit
  integer, `genesis_seed` and `chain_hash` 32 bytes, and a public key of the
  size the scheme takes. The hash keeps only the low 32 bits of the period and
  the low 64 of the genesis time and has no length prefixes, so a relay could
  serve info with forged timing, or bytes moved between the key and the seed,
  that still matched a pinned chain hash. `Drand.ChainInfo.hash/1` raises
  `ArgumentError` for timing out of range instead of truncating it.

[Unreleased]: https://github.com/truestamp/drand-ex/commits/main
