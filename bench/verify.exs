# Measures what verification costs: one beacon at a time per chain, parsing,
# a chained run, and throughput under concurrent callers.
#
#     mix run bench/verify.exs
#     mix run bench/verify.exs --iterations 5000 --seconds 5
#
# It uses only the library and the captured rounds in test/vectors, so it
# needs no network and no extra dependencies. Numbers are wall-clock times in
# microseconds (mean, median, 99th percentile, min and max) on this machine; compare runs on the same machine only.

{opts, _args} =
  OptionParser.parse!(System.argv(), strict: [iterations: :integer, seconds: :integer])

iterations = Keyword.get(opts, :iterations, 2_000)
seconds = Keyword.get(opts, :seconds, 3)

alias Drand.{Beacon, Chains, ChainInfo, Verify}

vectors = Path.expand("../test/vectors/live", __DIR__)

load = fn name ->
  doc = vectors |> Path.join("#{name}.json") |> File.read!() |> JSON.decode!()
  {:ok, info} = ChainInfo.from_map(doc["info"])
  beacons = for raw <- doc["beacons"], do: raw |> Beacon.from_map() |> elem(1)
  {info, beacons, List.last(doc["beacons"])}
end

stats = fn label, times ->
  sorted = Enum.sort(times)
  n = length(sorted)
  pick = fn q -> Enum.at(sorted, min(n - 1, trunc(q * n))) end
  mean = Enum.sum(sorted) / n

  IO.puts(
    String.pad_trailing(label, 38) <>
      Enum.map_join(
        [
          mean: mean,
          median: pick.(0.5),
          p99: pick.(0.99),
          min: hd(sorted),
          max: List.last(sorted)
        ],
        "  ",
        fn {k, v} -> "#{k} #{:erlang.float_to_binary(v / 1, decimals: 1)}" end
      ) <> "  (#{round(1_000_000 / mean)}/s)"
  )
end

# Microseconds, measured in nanoseconds so that sub-microsecond calls show.
time = fn fun ->
  start = System.monotonic_time(:nanosecond)
  fun.()
  (System.monotonic_time(:nanosecond) - start) / 1000
end

IO.puts(
  "drand verify bench: #{iterations} iterations, #{System.schedulers_online()} schedulers, " <>
    "OTP #{System.otp_release()}, Elixir #{System.version()}\n"
)

for {name, chain} <- [
      {"mainnet-quicknet", Chains.quicknet()},
      {"mainnet-default", Chains.default()},
      {"testnet-quicknet-t", Chains.testnet_quicknet()},
      {"testnet-default", Chains.testnet_default()}
    ] do
  {info, beacons, raw} = load.(name)
  ^chain = info
  beacon = List.last(beacons)

  # Warm up the NIF and the code paths.
  for _ <- 1..50, do: :ok = Verify.verify(chain, beacon)

  stats.(
    "verify #{name}",
    for(_ <- 1..iterations, do: time.(fn -> :ok = Verify.verify(chain, beacon) end))
  )

  stats.(
    "from_map #{name}",
    for(_ <- 1..iterations, do: time.(fn -> {:ok, _} = Beacon.from_map(raw) end))
  )

  stats.(
    "verify_chain #{name} (#{length(beacons)})",
    for(
      _ <- 1..max(div(iterations, 10), 10),
      do: time.(fn -> :ok = Verify.verify_chain(chain, beacons) end)
    )
  )
end

{chain, beacon} =
  {Chains.quicknet(), "mainnet-quicknet" |> load.() |> elem(1) |> List.last()}

IO.puts("\nthroughput, quicknet, #{seconds}s per level:")

for callers <- Enum.uniq([1, System.schedulers_online(), 4 * System.schedulers_online()]) do
  deadline = System.monotonic_time(:millisecond) + seconds * 1000

  counts =
    1..callers
    |> Task.async_stream(
      fn _ ->
        Stream.repeatedly(fn -> :ok = Verify.verify(chain, beacon) end)
        |> Stream.take_while(fn _ -> System.monotonic_time(:millisecond) < deadline end)
        |> Enum.count()
      end,
      max_concurrency: callers,
      timeout: :infinity
    )
    |> Enum.map(fn {:ok, n} -> n end)

  IO.puts(
    "  #{String.pad_leading(Integer.to_string(callers), 4)} callers: " <>
      "#{round(Enum.sum(counts) / seconds)} verifies/s"
  )
end
