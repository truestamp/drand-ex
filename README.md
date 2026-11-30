# Drand

[![CI](https://github.com/truestamp/drand-ex/actions/workflows/ci.yml/badge.svg)](https://github.com/truestamp/drand-ex/actions/workflows/ci.yml)

An Elixir client for [drand](https://drand.love), the League of Entropy's
distributed randomness beacon. It fetches rounds from drand's HTTP relays,
verifies every round's BLS signature against a pinned chain before handing it
over, and watches chains for new rounds.

```elixir
{:ok, client} = Drand.Client.new(chain: Drand.Chains.quicknet())

{:ok, beacon} = Drand.latest(client, max_lag: 2)
beacon.round       #=> 34388815
beacon.randomness  #=> <<32 bytes>>

{:ok, beacon} = Drand.get(client, 1_000)
```

The API follows the shape of drand's Go client (`Get`, `Watch`, `Info`,
`RoundAt`) in idiomatic Elixir: tagged tuples, plain structs, and a watcher
process that sends messages or feeds a `Stream`.

## Installation

Not yet on Hex. Until it is, depend on it from GitHub, pinned to a commit or
tag:

```elixir
def deps do
  [
    {:drand, github: "truestamp/drand-ex", ref: "<commit or tag>"}
  ]
end
```

Once published, `{:drand, "~> 0.1"}` will do. Requires Elixir 1.18+ and
Erlang/OTP 26+.

[`Req`](https://hex.pm/packages/req) is an optional dependency. Fetching rounds
with the default transport, `Drand.HTTP`, needs it, so add `{:req, "~> 0.7"}`
to your deps; without it `Drand.Client.new/1` needs a `:transport` of your own
and otherwise returns `{:error, {:invalid_transport, Drand.HTTP}}`. Verifying
rounds (`Drand.verify/2`, `Drand.Verify`) needs no HTTP at all.

Signature verification is a Rust NIF over Supranational's
[`blst`](https://github.com/supranational/blst).

**From Hex, nothing else is needed on these platforms.** A Hex release ships
the checksums of precompiled NIFs, and the one for your platform is
downloaded from the GitHub release and checked against them, through
[`rustler_precompiled`](https://github.com/philss/rustler_precompiled). The
platforms are:

- macOS on Apple silicon and Intel
- Linux with glibc 2.35 or newer, on x86_64, aarch64, 32-bit ARM (hard
  float) and RISC-V 64
- Alpine and other musl systems, on x86_64 and aarch64
- Windows x86_64 (MSVC and GNU)

**Elsewhere, or as a GitHub or path dependency, the NIF is built from
source** by [Rustler](https://github.com/rusterlium/rustler). Every machine
that compiles it, CI and Docker builders included, then needs Rust 1.85 or
newer and a C compiler (`blst` is C and assembly), plus `{:rustler, "~>
0.38.0", runtime: false}` in your deps. Set `DRAND_BUILD=1` to build from
source even when a precompiled NIF exists.

The NIF is built for any CPU of its architecture, not tuned to the build
machine, so a release compiled on a CI or Docker builder runs on any host of
that architecture.

CI tests every supported Elixir and OTP pair on Ubuntu x86_64, and the suite
on macOS (Apple silicon), Linux arm64 and Windows. It builds the NIF with
Rust 1.85 and the latest stable. Each precompiled NIF is installed into a
fresh app without Rust and checked against real rounds on every platform
with a native runner (Linux x86_64 and aarch64, glibc and musl; macOS on both
architectures; Windows MSVC), before any release.

## Usage

### Choosing what to trust

Every round is verified against the client's chain info, so the chain info
must come from somewhere you trust. Pin it in code:

```elixir
# Built-in, compiled in, chain hash checked at compile time
Drand.Client.new(chain: Drand.Chains.quicknet())

# Or pin only the chain hash
Drand.Client.new(chain_hash: "52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971")
```

A chain hash of one of the chains below gives that chain's built-in info, with
no request. For any other chain, the info is fetched from the relays and must
hash to the pinned value. The chain hash does not cover the chain's scheme, so
for such a chain pin the whole info with `chain:` if you can. A chain whose
scheme this library cannot verify, such as `evmnet`, is refused with
`{:error, {:unsupported_scheme, id}}`.

| Chain | Function | Scheme | Period |
|---|---|---|---|
| mainnet `quicknet` | `Drand.Chains.quicknet/0` | `bls-unchained-g1-rfc9380` | 3s |
| mainnet `default` | `Drand.Chains.default/0` | `pedersen-bls-chained` | 30s |
| testnet `quicknet-t` | `Drand.Chains.testnet_quicknet/0` | `bls-unchained-g1-rfc9380` | 3s |
| testnet `default` | `Drand.Chains.testnet_default/0` | `pedersen-bls-chained` | 25s |

For testnet chains, pass `relays: Drand.Chains.testnet_relays()`.

### Fetching rounds

```elixir
{:ok, beacon} = Drand.get(client, 1_000)
{:ok, beacon} = Drand.latest(client)

# Refuse a latest round more than 2 rounds behind the clock: a stalled
# beacon keeps answering 200 with an old round.
{:ok, beacon} = Drand.latest(client, max_lag: 2)
```

Relays are tried in order (by default the three drand.sh relays over the v2
API, then Cloudflare over v1). A relay that fails, takes too long, sends too
much or sends malformed JSON, answers with the wrong round or serves a round
that does not verify is skipped. If every relay fails, the error lists each
one's reason:

```elixir
{:error, {:all_relays_failed, [{"https://api.drand.sh", {:http_status, 500}}, ...]}}
```

Some requests are refused before any relay is asked, so the error is the same
whichever relay would have answered:

```elixir
Drand.get(client, 0)          #=> {:error, {:invalid_round, 0}} (use latest/2)
Drand.get(client, 2 ** 64)    #=> {:error, {:invalid_round, 18446744073709551616}}
Drand.get(client, far_ahead)  #=> {:error, {:future_round, far_ahead, latest_possible}}
Drand.latest(client, maxlag: 2)  #=> {:error, {:invalid_option, {:maxlag, 2}}}
```

Rounds are unsigned 64-bit integers in drand's protocol, so only
`1..2^64-1` is a round. A round counts as future when it is past the round
after the one the clock gives for 30 seconds from now, which leaves room for
a clock that runs slow.

### Timing

drand rounds are produced on a fixed schedule, so round numbers and times
convert without a request:

```elixir
Drand.round_at(client)                 # the newest round now
Drand.round_at(client, ~U[2026-01-01 00:00:00Z])
Drand.round_time(client, 1_000)        # {:ok, time}: when round 1000 was produced
```

`round_time/2` returns `{:error, :out_of_range}` for a round whose time is
after the year 9999, which `DateTime` cannot represent.

### Watching

drand's relays have no push mechanism over HTTP, and drand's own Go and
JavaScript clients watch by polling. Because round times are known in advance,
`Drand.Watcher` sleeps until each round is due and fetches it once:

```elixir
{:ok, _pid} = Drand.Watcher.start_link(client: client, every: 20)

receive do
  {:drand_beacon, _watcher, beacon} -> IO.inspect(beacon.round)
  {:drand_missed, _watcher, round, reason} -> IO.inspect({round, reason})
end

# Or as a stream
client |> Drand.Watcher.stream() |> Stream.take(5) |> Enum.to_list()
```

`every: 20` on quicknet delivers one round a minute (rounds divisible by 20).

Rounds arrive at most once and in increasing order. When a newer round is
already due (after a failing or slow fetch, or a laptop waking from sleep), the
watcher moves on to it rather than delivering rounds that have passed. Round
times come from the local clock, so keep it synchronised with NTP.

Each round is fetched with `Drand.get/3` and so verified; a round that cannot
be fetched in time arrives as `{:drand_missed, ...}`. To route a watcher's
requests elsewhere, give its client a `Drand.Transport`.

To run a watcher under a supervisor, give it a registered `:subscriber` and
start it after that process in a `:rest_for_one` supervisor; its child spec
requires `:subscriber` and is `restart: :transient`:

```elixir
children = [
  {MyApp.RandomnessConsumer, name: MyApp.RandomnessConsumer},
  {Drand.Watcher, client: client, subscriber: MyApp.RandomnessConsumer}
]

Supervisor.start_link(children, strategy: :rest_for_one)
```

### Verifying stored rounds

```elixir
{:ok, beacon} = Drand.Beacon.from_map(stored_json)
:ok = Drand.verify(Drand.Chains.quicknet(), beacon)

# Check a run of chained rounds links up
:ok = Drand.Verify.verify_chain(Drand.Chains.default(), beacons)
```

`Drand.Beacon.to_map/1` and `Drand.ChainInfo.to_map/1` give JSON-ready maps
for storage. `Drand.verify/2` checks the sizes of every field before any
hashing or pairing, and returns an error, never an exception, for a beacon
with any term in any field.

### Your own HTTP stack

Implement `Drand.Transport` (one callback: GET a URL, return the decoded JSON)
to route requests through your own client, rate limiter or cache. URL
building, parsing, verification and failover stay in this library:

```elixir
defmodule MyApp.DrandTransport do
  @behaviour Drand.Transport

  @impl true
  def get(url, _opts) do
    case MyApp.HTTP.get(url) do
      {:ok, %{status: 200, body: body}} when is_map(body) -> {:ok, body}
      {:ok, %{status: status}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end
end

Drand.Client.new(chain: Drand.Chains.quicknet(), transport: MyApp.DrandTransport)
```

Return `{:error, reason}` for every failure. A transport that raises, throws,
exits or returns anything else still fails only that relay, and the client
moves on to the next one, but the error it records is less useful. Bound what
a relay can make your transport do: how much it reads and how long it waits.

The default transport, `Drand.HTTP`, uses `Req` and treats every relay as
hostile:

- it reads at most 64 KiB of body (`:max_body_bytes`) and never decompresses
  it, so neither a huge body nor a compression bomb can fill memory;
- each request runs in a process with a memory cap, so neither huge headers
  nor an endless stream of interim (1xx) responses can fill memory either;
- each request must finish within 10 seconds (`:timeout`), from DNS to the
  last byte, so a relay sending one byte at a time cannot hold a call open;
- it does not follow redirects, so a relay answering 3xx counts as failed;
- its errors never carry the response body.

```elixir
Drand.Client.new(
  chain: Drand.Chains.quicknet(),
  transport_opts: [timeout: 5_000, req_options: [receive_timeout: 2_000]]
)
```

`req_options` are merged over its defaults (`retry: false`,
`redirect: false`, `receive_timeout: 5_000`), except the ones that would undo
those bounds, which are always overridden. To follow redirects, for example
for `http://drand.cloudflare.com`, which redirects to https, pass
`req_options: [redirect: true, max_redirects: 2]`.

Relay URLs may not carry credentials, a query or a fragment. Pass credentials
to the transport instead, for example
`transport_opts: [req_options: [auth: {:basic, "user:pass"}]]`, so they never
appear in a relay URL or an error. `inspect/2` leaves a client's
`:transport_opts` out, and so does a watcher's status and crash report.

## Security model

The library's one promise is that a `Drand.Beacon` it returns was signed by
the chain you pinned. This section says what that rests on and what it does
not cover.

### What is trusted

- **The chain info you pin.** Either a struct from `Drand.Chains`, compiled
  in with each chain hash recomputed at compile time, or a chain hash you
  pass to `Drand.Client.new/1`. Every round is checked against it.
- **`blst`, the NIF, and the toolchain that compiles them** (Rust, a C
  compiler and their dependencies). The NIF's Rust dependencies are checked
  in CI with `cargo deny` for advisories, licenses and sources.
- **The local clock.** It decides how fresh `latest/2` with `:max_lag` must
  be, which rounds count as future, and when the watcher fetches. Keep it
  synchronised with NTP.

### What is not trusted

- **Relays and the network.** TLS keeps requests private, but integrity does
  not depend on it. A round is returned only if its BLS signature verifies
  against the pinned public key, so a relay that serves a forged, altered or
  wrong round costs only the time before the next relay is tried.
- **Every byte a relay sends**, the JSON shape it uses (v1 or v2), and any
  value a transport returns.

A relay can still refuse to answer, or answer with an old round when asked
for the latest one. Failover covers the first while any relay works, and
`latest/2` with `:max_lag` refuses the second.

### What is checked

- **Canonical encodings.** Public keys and signatures are accepted only in
  compressed form, 48 bytes for a G1 point and 96 for a G2 point, on the
  curve, in the prime-order subgroup and not the point at infinity.
  Uncompressed encodings of the same point are refused, so each valid
  signature has exactly one accepted byte string, and so one randomness
  (SHA-256 of the signature). A v1 relay's `randomness` field must equal that
  hash.
- **Bounds.** A round is an integer in `1..2^64-1` everywhere, so a relay
  cannot pass off an old round's signature under that round plus a multiple
  of 2^64. Chain info must have a period in `1..2^32-1`, a genesis time that
  fits a signed 64-bit integer, a 32-byte genesis seed and chain hash, and a
  public key of the size its scheme takes. A chained round's previous
  signature must be 96 bytes (on round 1, the chain's 32-byte genesis seed).
  Verification checks these sizes before it hashes the message or calls the
  NIF, so oversized input is refused at almost no cost.
- **Scheme.** The chain hash does not cover the scheme. For the chains in
  `Drand.Chains`, a pinned chain hash gives the built-in info without a
  request; for any other chain, pin the whole info with `chain:` if you can.
  A chain whose scheme cannot be verified is refused.

### Bounds on each request

The default transport, `Drand.HTTP`, bounds what a relay can make it do:

| Bound | Default | How to change it |
|---|---|---|
| Body size, never decompressed | 64 KiB | `:max_body_bytes` |
| Whole request, from DNS to the last byte | 10 s | `:timeout` |
| Wait between packets | 5 s | `req_options: [receive_timeout: ms]` |
| Redirects | not followed | `req_options: [redirect: true, max_redirects: 2]` |
| Retries | none: the next relay is the retry | |

So a call takes at most the number of relays times `:timeout`: 40 seconds for
the four default mainnet relays, and far less in practice. Errors never carry
a response body, and each relay's reason in `{:all_relays_failed, ...}` is cut
to 1 KiB.

### Failures stay contained

- A transport that raises, throws, exits or returns something unexpected
  fails only the relay it was called for.
- A `Drand.Watcher` survives any relay failure, which costs one
  round (`{:drand_missed, ...}`), and stops with reason `:normal` when its
  subscriber exits. Run it under a supervisor as shown in
  [Watching](#watching): a registered subscriber, then the watcher, in a
  `:rest_for_one` supervisor.
- Credentials never appear in relay URLs or errors, and `:transport_opts` are
  left out of `inspect/2`, `:sys.get_status/1` and crash reports.

### The NIF

- Verification runs on a dirty CPU scheduler and takes about 0.7 ms, so it
  never blocks the normal schedulers.
- `blst` is built with its `portable` feature, so a NIF compiled on one
  x86_64 or aarch64 machine runs on any CPU of that architecture. Without it,
  a NIF built on a CI runner or Docker builder with ADX crashed the whole node
  with SIGILL on a CPU without ADX.
- `blst` is built with `no-threads`, so it starts no threads the BEAM does
  not know about.
- A panic in the NIF is raised in the calling process as an `ErlangError`;
  it does not take the node down.

### Not covered

- **Secrecy.** drand randomness is public as soon as its round is produced.
  Commit to a future round before it exists; never use a round already out as
  a secret.
- **Availability.** If every relay is down or refuses service, calls fail.
- **Privacy from relays.** A relay sees your address and which rounds you ask
  for.

## Public relays

The relays in `Drand.Chains`, as checked by a live sweep and by
`mix test.live` on 2026-11-29. Every reachable relay served byte-identical
rounds, and every check passed: chain info, rounds 1 to 3, 1,000 and
1,000,000, random historic rounds, a fresh latest round and a consecutive run
through `Drand.Verify.verify_chain/2`.

| Relay | API | Chains served |
|---|---|---|
| `https://api.drand.sh`, `api2`, `api3` | v2 and v1 | quicknet, default |
| `https://drand.cloudflare.com` | v1 only (v2 paths are 404) | quicknet, default |
| `https://pl-us.testnet.drand.sh`, `pl-eu` | v2 and v1 | quicknet-t, testnet default |
| `https://testnet-api.drand.cloudflare.com` | v1 only | quicknet-t, testnet default |

- All of them also list the `evmnet` chains, which this library refuses
  cleanly (BN254 is not supported).
- StorSwift (`api.drand.secureweb3.com:6875`), named in drand's
  documentation, was unreachable, and is not in the default list.
- The plain-http drand.sh relays serve the same data;
  `http://drand.cloudflare.com` redirects to https.
- The v2 `/rounds/next` endpoint fails (500) on the mainnet relays, so the
  watcher does not use it.

## Supported schemes

| Scheme ID | Status |
|---|---|
| `pedersen-bls-chained` | supported (mainnet `default`) |
| `pedersen-bls-unchained` | supported (retired `fastnet`) |
| `bls-unchained-on-g1` | supported (early testnets) |
| `bls-unchained-g1-rfc9380` | supported (mainnet `quicknet`) |
| `bls-bn254-unchained-on-g1` | not supported: BN254 curve (`evmnet`); `Drand.Client.new/1` refuses it |

## Not supported

- **Gossipsub.** drand also publishes rounds over libp2p gossipsub, the only
  true push channel, but only the Go client speaks it and there is no
  maintained libp2p for Elixir.
- **gRPC.** drand has offered no public gRPC endpoints since about 2020.
- **evmnet** (BN254), as above.
- **Precompiled NIFs.** A private repository cannot serve release artifacts to
  `rustler_precompiled` without credentials, so the NIF builds from source.

## Testing

```sh
mix test            # unit, conformance, property and performance tests (no network)
mix test.live       # only the tests that call the public relays
mix check           # the Elixir gates: format, credo, dialyzer, audits, 100% coverage
```

The NIF has its own Rust checks, which CI runs on the latest stable Rust,
plus a build and test on Rust 1.85, the oldest supported:

```sh
cd native/drand_nif
cargo test --locked                            # unit and property tests
cargo clippy --locked --all-targets -- -D warnings
cargo fmt --check
cargo deny --locked check                      # advisories, licenses, bans, sources (deny.toml)
```

CI also reports the Rust tests' line coverage with `cargo llvm-cov`, as
information only: the NIF's entry points are exercised from Elixir, where
coverage must stay at 100%.

The offline suite needs no network. Its conformance tests use drand's own
known-answer vectors from its Go and JavaScript test suites, and rounds
captured from every public relay in both API versions' shapes, including
each relay's real answers to malformed requests. See
[`test/vectors/SOURCE.md`](https://github.com/truestamp/drand-ex/blob/main/test/vectors/SOURCE.md).
Every single-bit change to the signature of every captured round, and to a
previous signature, round or public key of each chain, must fail
verification, and keys and signatures must verify only in their canonical
compressed encoding, checked against a point decoder written independently
of `blst`. Property tests (StreamData) feed arbitrary JSON, relay URLs,
options and transport behaviour (results, raises, throws and exits) to the
public functions, and check timing over the whole `1..2^64-1` round range.

`mix test.live` checks every relay in `Drand.Chains`, for every supported
chain and over each API version the relay serves: rounds 1 and 1,000,000, a
historic round and a run of rounds byte-identical to the captures, a fresh
latest round, agreement between relays, chain info, and a clean refusal of
the `evmnet` chains. It makes a few hundred small requests. A relay that is
known to be down can be skipped by URL, and its tests are then reported as
skipped:

```sh
DRAND_LIVE_SKIP=https://api3.drand.sh mix test.live
```

The scheduled CI job reads the same list from the repository variable
`DRAND_LIVE_SKIP`.

## Benchmarks and burn-in

The benchmarks use [Benchee](https://github.com/bencheeorg/benchee), a
dev-only dependency, and need no network except `live.exs`. Compare numbers
from the same machine only.

```sh
mix run bench/verify.exs       # each scheme; NIF vs full path; rejecting bad rounds; chained runs
mix run bench/pipeline.exs     # parsing; a whole Drand.get in memory and over HTTP; failover
mix run bench/throughput.exs   # calls per second as concurrent callers increase
mix run bench/live.exs         # latency of each public relay, a few requests a second apart
```

On a 16-core Apple M3 Max (OTP 29, Elixir 1.20), 2026-11-29:

- **Verification dominates.** One quicknet round takes about 0.7 ms to
  verify and a `default` round about 0.8 ms, nearly all of it the pairing
  check in `blst`. A whole `Drand.get/2` from a relay on localhost takes
  about 0.8 ms: parsing, checks, HTTP and the bounded request process add
  about 0.1 ms.
- **Bad input is cheap to refuse.** A wrong-length signature, an
  out-of-range round or a randomness mismatch is refused in under 0.5 µs,
  before any hashing. The most a hostile relay can make a client spend is one
  pairing check, by sending a well-formed signature over the wrong message.
- **Failover is cheap**, except past a relay that never answers, which costs
  the whole `:timeout` by design. Past a refused connection, a 500, bad JSON,
  an oversized body or a bad signature, the next relay answers within about
  1.7 ms in total. A relay sending endless 1xx responses is cut off at the
  request's memory cap in about 27 ms.
- **Throughput scales with the dirty CPU schedulers**, to about 17,000
  verifications a second on 16 cores, and levels off beyond them.

`bench/burn_in.exs` drives the library hard and checks for leaks,
degradation and crashes:

```sh
mix run bench/burn_in.exs                                    # 5 minutes
mix run bench/burn_in.exs --seconds 900 --out tmp/burn-in.md
```

It runs three loads at once:

- **Verification:** genuine rounds of every scheme, the same rounds with a
  bit flipped or the round changed, and random bytes passed straight to the
  NIF.
- **Fetching:** `Drand.get/2` over real sockets, putting each hostile relay
  behaviour in front of a good relay. The behaviours are hanging, slow drip,
  oversized bodies, endless 1xx responses, bad JSON, 500s, refused or closed
  connections and bad signatures.
- **Watcher churn:** watchers and streams started, cancelled, abandoned and
  given fetches that fail.

The relay it fetches from runs on localhost in a separate OS process, so the
library's measurements are its own. Never point a load at a public relay.

Every result must match its input. Afterwards, memory, the OS process's
resident memory (RSS, where a leak in the Rust NIF would show), processes,
sockets, ETS tables and atoms must return to the baseline taken after a
warm-up. The script exits 1 on any failure.

A 15-minute run on the same machine made 17.8 million verifications,
930,000 fetches and 9,600 watchers and streams. Every check passed:

| Measure | Result |
|---|---|
| Mismatched results | 0 |
| Error logs | 0 |
| Crashes | 0 |
| Processes | 141 at baseline and 141 at the end |
| BEAM memory | 73.9 MiB at baseline, 72.4 MiB at the end |
| RSS under load | flat (246.6 MiB in the second quarter, 247.2 MiB in the last) |
| Verification p99 latency | 2.4 ms throughout |

CI runs a three-minute burn-in weekly, alongside the live tests.

## License

Apache License 2.0. See [LICENSE](https://github.com/truestamp/drand-ex/blob/main/LICENSE).
