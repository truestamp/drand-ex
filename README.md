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

The repository is private, so depend on it from GitHub, pinned to a commit or
tag:

```elixir
def deps do
  [
    {:drand, github: "truestamp/drand-ex", ref: "<commit or tag>"}
  ]
end
```

Requires Elixir 1.18+ and Erlang/OTP 26+.

Signature verification is a Rust NIF (over Supranational's
[`blst`](https://github.com/supranational/blst)), compiled with the rest of
your app by [Rustler](https://github.com/rusterlium/rustler). Every machine
that compiles this library, CI and Docker builders included, needs:

- Rust 1.85 or newer (`rustup` or your distribution's package)
- a C compiler (`blst` is C and assembly)

## Usage

### Choosing what to trust

Every round is verified against the client's chain info, so the chain info
must come from somewhere you trust. Pin it in code:

```elixir
# Built-in, compiled in, chain hash checked at compile time
Drand.Client.new(chain: Drand.Chains.quicknet())

# Or pin only the chain hash: the info is fetched and must hash to it
Drand.Client.new(chain_hash: "52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971")
```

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
API, then Cloudflare over v1). A relay that fails, sends malformed JSON,
answers with the wrong round or serves a round that does not verify is
skipped. If every relay fails, the error lists each one's reason:

```elixir
{:error, {:all_relays_failed, [{"https://api.drand.sh", {:http_status, 500}}, ...]}}
```

### Timing

drand rounds are produced on a fixed schedule, so round numbers and times
convert without a request:

```elixir
Drand.round_at(client)                 # the newest round now
Drand.round_at(client, ~U[2026-01-01 00:00:00Z])
Drand.round_time(client, 1_000)        # when round 1000 was produced
```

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

### Verifying stored rounds

```elixir
{:ok, beacon} = Drand.Beacon.from_map(stored_json)
:ok = Drand.verify(Drand.Chains.quicknet(), beacon)

# Check a run of chained rounds links up
:ok = Drand.Verify.verify_chain(Drand.Chains.default(), beacons)
```

`Drand.Beacon.to_map/1` and `Drand.ChainInfo.to_map/1` give JSON-ready maps
for storage.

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

The default transport, `Drand.HTTP`, uses `Req`; pass
`transport_opts: [req_options: [...]]` to adjust it.

## Supported schemes

| Scheme ID | Status |
|---|---|
| `pedersen-bls-chained` | supported (mainnet `default`) |
| `pedersen-bls-unchained` | supported (retired `fastnet`) |
| `bls-unchained-on-g1` | supported (early testnets) |
| `bls-unchained-g1-rfc9380` | supported (mainnet `quicknet`) |
| `bls-bn254-unchained-on-g1` | not supported: BN254 curve (`evmnet`) |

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
mix test            # unit, conformance and property tests (no network)
mix test.live       # also call the public relays
mix check           # every CI gate: format, credo, dialyzer, audits, coverage
```

The conformance tests use drand's own known-answer vectors from its Go and
JavaScript test suites, plus rounds captured from mainnet and testnet in both
API versions. See [`test/vectors/SOURCE.md`](https://github.com/truestamp/drand-ex/blob/main/test/vectors/SOURCE.md).

## License

Apache License 2.0. See [LICENSE](https://github.com/truestamp/drand-ex/blob/main/LICENSE).
