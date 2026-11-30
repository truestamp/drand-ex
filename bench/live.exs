# Latency of each public relay, measured politely: a few sequential requests
# per relay and chain, a second apart. Relays are measured in parallel, but
# no relay ever sees more than one request a second. For information, not a
# load test: never point the throughput benchmark or the burn-in at a public
# relay.
#
#     mix run bench/live.exs
#     mix run bench/live.exs --samples 10

Code.require_file("support/data.exs", __DIR__)

alias Drand.{Chains, Client}
alias Drand.Bench.Data

{opts, _} = OptionParser.parse!(System.argv(), strict: [samples: :integer])
samples = Keyword.get(opts, :samples, 5)

networks = [
  {[quicknet: Chains.quicknet(), default: Chains.default()], Chains.mainnet_relays()},
  {[quicknet_t: Chains.testnet_quicknet(), default_t: Chains.testnet_default()],
   Chains.testnet_relays()}
]

# One relay's rows: each chain in turn, `samples` rounds of a historic get and
# a latest, a second apart.
measure = fn relay, chains ->
  for {name, chain} <- chains do
    client = Client.new!(chain: chain, relays: [relay])
    latest = Drand.round_at(chain)

    results =
      for i <- 1..samples do
        if i > 1, do: Process.sleep(1_000)
        round = 1 + :rand.uniform(max(latest - 100, 1))
        {get_us, get} = :timer.tc(fn -> Drand.get(client, round) end)
        {latest_us, last} = :timer.tc(fn -> Drand.latest(client, max_lag: 2) end)
        {div(get_us, 1000), get, div(latest_us, 1000), last}
      end

    errors = for {_, a, _, b} <- results, r <- [a, b], not match?({:ok, _}, r), do: r
    get = Data.percentiles(for {g, _, _, _} <- results, do: g)
    last = Data.percentiles(for {_, _, l, _} <- results, do: l)
    {relay, name, get, last, errors}
  end
end

rows =
  networks
  |> Enum.flat_map(fn {chains, relays} -> for relay <- relays, do: {relay, chains} end)
  |> Task.async_stream(fn {relay, chains} -> measure.(relay, chains) end,
    max_concurrency: 16,
    timeout: :infinity,
    ordered: true
  )
  |> Enum.flat_map(fn {:ok, rows} -> rows end)

IO.puts("#{samples} samples per relay and chain, one request a second; times in ms\n")

IO.puts(
  String.pad_trailing("relay", 52) <>
    String.pad_trailing("chain", 12) <> "get p50  max   latest p50  max   errors"
)

for {relay, name, get, last, errors} <- rows do
  IO.puts(
    String.pad_trailing("#{relay.url} (#{relay.api})", 52) <>
      String.pad_trailing("#{name}", 12) <>
      String.pad_trailing("#{get.p50}", 5) <>
      String.pad_trailing("#{get.max}", 9) <>
      String.pad_trailing("#{last.p50}", 5) <>
      String.pad_trailing("#{last.max}", 6) <>
      if(errors == [], do: "0", else: "#{length(errors)}: #{inspect(hd(errors), limit: 5)}")
  )
end
