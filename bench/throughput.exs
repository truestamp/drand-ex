# How throughput scales with concurrent callers: verifications per second on
# each live scheme, and whole Drand.get/2 calls per second against a relay on
# localhost.
#
#     mix run bench/throughput.exs
#     mix run bench/throughput.exs --seconds 10
#
# The NIF runs on dirty CPU schedulers, one verification per scheduler at a
# time, so verification should scale to about the number of dirty CPU
# schedulers and then level off. No public relay is contacted.

Code.require_file("support/data.exs", __DIR__)

alias Drand.Bench.{Data, LocalRelay}

{opts, _} = OptionParser.parse!(System.argv(), strict: [seconds: :integer])
seconds = Keyword.get(opts, :seconds, 3)
dirty = :erlang.system_info(:dirty_cpu_schedulers_online)

IO.puts(
  "#{System.schedulers_online()} schedulers, #{dirty} dirty CPU schedulers, " <>
    "OTP #{System.otp_release()}, Elixir #{System.version()}, #{seconds}s per level\n"
)

# Runs `fun` in `callers` concurrent loops for `seconds`; returns calls/s and
# per-call latency percentiles in microseconds.
measure = fn callers, fun ->
  deadline = System.monotonic_time(:millisecond) + seconds * 1000

  samples =
    1..callers
    |> Task.async_stream(
      fn _ ->
        Stream.repeatedly(fn ->
          start = System.monotonic_time(:microsecond)
          fun.()
          System.monotonic_time(:microsecond) - start
        end)
        |> Stream.take_while(fn _ -> System.monotonic_time(:millisecond) < deadline end)
        |> Enum.to_list()
      end,
      max_concurrency: callers,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, times} -> times end)

  {round(length(samples) / seconds), Data.percentiles(samples)}
end

levels = Enum.uniq(Enum.sort([1, 2, 4, div(dirty, 2), dirty, 2 * dirty, 4 * dirty]))

report = fn label, fun ->
  IO.puts(label)
  IO.puts("  callers      calls/s    p50 µs    p99 µs")

  for callers <- levels, callers > 0 do
    {rate, p} = measure.(callers, fun)

    IO.puts(
      "  #{String.pad_leading("#{callers}", 7)}  #{String.pad_leading("#{rate}", 11)}" <>
        "  #{String.pad_leading("#{p.p50}", 8)}  #{String.pad_leading("#{p.p99}", 8)}"
    )
  end

  IO.puts("")
end

by_scheme = Data.genuine_by_scheme()

for scheme <- ["bls-unchained-g1-rfc9380", "pedersen-bls-chained"] do
  {info, beacon} = by_scheme[scheme]
  report.("Drand.verify/2, #{scheme}", fn -> :ok = Drand.verify(info, beacon) end)
end

chain = Drand.Chains.quicknet()
{_chain, beacons} = Enum.find(Data.sweep_rounds(), fn {c, _} -> c == chain end)
local = LocalRelay.start(Data.relay_rounds())
client = Data.client(chain, [LocalRelay.url(local, "ok")])
rounds = List.to_tuple(Enum.map(beacons, & &1.round))
{:ok, _} = Drand.get(client, elem(rounds, 0))

report.("Drand.get/2 via Drand.HTTP, localhost relay, quicknet", fn ->
  {:ok, _} = Drand.get(client, elem(rounds, :rand.uniform(tuple_size(rounds)) - 1))
end)

LocalRelay.stop(local)
