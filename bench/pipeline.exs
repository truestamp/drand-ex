# What the library costs around verification: parsing relay JSON, and a whole
# Drand.get/2 through an in-memory transport and through Drand.HTTP against a
# relay on localhost, including failover.
#
#     mix run bench/pipeline.exs
#     mix run bench/pipeline.exs --time 10
#
# No public relay is contacted: the HTTP cases use a local relay
# (bench/support/local_relay.exs). Compare runs on the same machine only.

Code.require_file("support/data.exs", __DIR__)

alias Drand.Bench.{Data, LocalRelay}
alias Drand.{Beacon, ChainInfo, Relay, Scheme}

{opts, _} = OptionParser.parse!(System.argv(), strict: [time: :integer])
time = Keyword.get(opts, :time, 3)
config = [time: time, warmup: 1, memory_time: 0.5, print: [fast_warning: false]]

chain = Drand.Chains.quicknet()
{_chain, [beacon | _]} = Enum.find(Data.sweep_rounds(), fn {c, _} -> c == chain end)
v2 = Data.relay_body(beacon)
v1 = Beacon.to_map(beacon)
body = JSON.encode!(v2)
info_map = ChainInfo.to_map(chain)
{:ok, scheme} = Scheme.fetch(chain.scheme)
{:ok, default_scheme} = Scheme.fetch("pedersen-bls-chained")
relay = %Relay{url: "https://api.drand.sh", api: :v2}
hex = ChainInfo.hex_hash(chain)

# 1. Parsing and message building: what runs before the pairing check.
Benchee.run(
  %{
    "JSON.decode a relay body" => fn -> {:ok, _} = JSON.decode(body) end,
    "Beacon.from_map v2 (derives randomness)" => fn -> {:ok, _} = Beacon.from_map(v2) end,
    "Beacon.from_map v1 (checks randomness)" => fn -> {:ok, _} = Beacon.from_map(v1) end,
    "ChainInfo.from_map (rehashes the chain)" => fn -> {:ok, _} = ChainInfo.from_map(info_map) end,
    "Scheme.message unchained" => fn -> {:ok, _} = Scheme.message(scheme, 34_000_000, nil) end,
    "Scheme.message chained" => fn ->
      {:ok, _} = Scheme.message(default_scheme, 5_000_000, :binary.copy(<<7>>, 96))
    end,
    "Relay.round_url" => fn -> Relay.round_url(relay, hex, 34_000_000) end
  },
  [title: "Parsing and message building"] ++ config
)

# 2. A whole Drand.get/2. The in-memory transport shows the library's own
#    cost (parse, checks, verify); the localhost relay adds Req, Finch, the
#    socket and Drand.HTTP's bounded request process.
defmodule Drand.Bench.MemoryTransport do
  @behaviour Drand.Transport
  @impl true
  def get(_url, opts), do: {:ok, Keyword.fetch!(opts, :body)}
end

local = LocalRelay.start(Data.relay_rounds())
ok = LocalRelay.url(local, "ok")
refused = LocalRelay.refused_url()

memory =
  Drand.Client.new!(
    chain: chain,
    relays: ["http://memory.invalid"],
    transport: Drand.Bench.MemoryTransport,
    transport_opts: [body: v2]
  )

round_url = Relay.round_url(%Relay{url: ok, api: :v2}, hex, beacon.round)

local_client = Data.client(chain, [ok])

# Warm the connection pool, so the first sample is not a TCP connect.
{:ok, _} = Drand.get(local_client, beacon.round)

Benchee.run(
  %{
    "Drand.get, in-memory transport" => fn -> {:ok, _} = Drand.get(memory, beacon.round) end,
    "Drand.get, localhost relay" => fn ->
      {:ok, _} = Drand.get(local_client, beacon.round)
    end,
    "Drand.HTTP.get alone, localhost" => fn -> {:ok, _} = Drand.HTTP.get(round_url, []) end,
    "Req.get alone, localhost (no bounds)" => fn ->
      {:ok, %{status: 200}} = Req.get(round_url, retry: false)
    end
  },
  [title: "One fetch"] ++ config
)

# 3. Failover: what each kind of failed relay costs before the next relay
#    answers. A relay that hangs costs the whole :timeout, by design; it is
#    left out here because it would only measure the timeout.
failover = fn first -> Data.client(chain, [first, ok]) end

Benchee.run(
  Map.new(
    [
      {"connection refused", refused},
      {"HTTP 500", LocalRelay.url(local, "e500")},
      {"invalid JSON", LocalRelay.url(local, "badjson")},
      {"signature fails verification", LocalRelay.url(local, "badsig")},
      {"body over the cap", LocalRelay.url(local, "big")},
      {"endless 1xx responses", LocalRelay.url(local, "interim")}
    ],
    fn {label, url} ->
      client = failover.(url)
      {"#{label}, then a good relay", fn -> {:ok, _} = Drand.get(client, beacon.round) end}
    end
  ),
  [title: "Failover to a second relay"] ++ config
)

LocalRelay.stop(local)
