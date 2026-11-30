# Latency of each public relay, measured politely: a few sequential requests
# per relay, a second apart. For information, not a load test: never point
# the throughput benchmark or the burn-in at a public relay.
#
#     mix run bench/live.exs
#     mix run bench/live.exs --samples 10

alias Drand.{Chains, Client}

{opts, _} = OptionParser.parse!(System.argv(), strict: [samples: :integer])
samples = Keyword.get(opts, :samples, 5)

percentiles = fn times ->
  sorted = Enum.sort(times)
  at = fn q -> Enum.at(sorted, min(length(sorted) - 1, trunc(q * length(sorted)))) end
  {at.(0.5), List.last(sorted)}
end

targets =
  for {network, chains, relays} <- [
        {"mainnet", [quicknet: Chains.quicknet(), default: Chains.default()],
         Chains.mainnet_relays()},
        {"testnet", [quicknet_t: Chains.testnet_quicknet(), default_t: Chains.testnet_default()],
         Chains.testnet_relays()}
      ],
      relay <- relays,
      {name, chain} <- chains do
    {network, name, chain, relay}
  end

IO.puts("#{samples} samples per relay and chain, one request a second; times in ms\n")

IO.puts(
  String.pad_trailing("relay", 52) <>
    String.pad_trailing("chain", 12) <> "get p50  max   latest p50  max   errors"
)

for {_network, name, chain, relay} <- targets do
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
  {g50, gmax} = percentiles.(for {g, _, _, _} <- results, do: g)
  {l50, lmax} = percentiles.(for {_, _, l, _} <- results, do: l)
  label = "#{relay.url} (#{relay.api})"

  IO.puts(
    String.pad_trailing(label, 52) <>
      String.pad_trailing("#{name}", 12) <>
      String.pad_trailing("#{g50}", 5) <>
      String.pad_trailing("#{gmax}", 9) <>
      String.pad_trailing("#{l50}", 5) <>
      String.pad_trailing("#{lmax}", 6) <>
      if(errors == [], do: "0", else: "#{length(errors)}: #{inspect(hd(errors), limit: 5)}")
  )
end
