# Burn-in: drives the library hard for a while and checks that nothing leaks,
# degrades or crashes.
#
#     mix run bench/burn_in.exs                      # 5 minutes
#     mix run bench/burn_in.exs --seconds 900 --out tmp/burn-in.md
#
# Three loads run at once, against a relay on localhost only (never a public
# relay). The relay runs in its own OS process (bench/support/relay_server.exs),
# so everything measured here is the library's:
#
# - verify: genuine rounds of every scheme (must verify), the same rounds with
#   one bit flipped or the round changed (must not), and random bytes straight
#   into the NIF (must return an error, never crash)
# - fetch: Drand.get/2 through Drand.HTTP over real sockets, with relay lists
#   that put each hostile behaviour (hang, slow drip, oversized body, endless
#   1xx responses, bad JSON, 500, refused connection, bad signature, closed
#   connection) in front of a good relay, plus lists with no good relay
# - watchers: watchers and streams started, cancelled, abandoned and given
#   fetch functions that raise, with subscribers that exit normally or are
#   killed
#
# Every result is checked against what that input must produce. Memory (BEAM
# and the OS process's RSS, which is where a leak in the Rust NIF would
# show), processes, ports, ETS tables, atoms and run queues are sampled
# throughout. After the load stops, everything must return to the baseline
# taken after a warm-up. The script exits 1 if any check fails.

Code.require_file("support/data.exs", __DIR__)

defmodule Drand.Bench.ErrorCounter do
  @moduledoc false
  # A :logger handler counting error-level events, and keeping the first few.
  def adding_handler(config) do
    :persistent_term.put({__MODULE__, :counter}, :counters.new(1, [:atomics]))
    {:ok, config}
  end

  def log(%{level: level} = event, _config)
      when level in [:error, :critical, :alert, :emergency] do
    counter = :persistent_term.get({__MODULE__, :counter})
    :counters.add(counter, 1, 1)

    if :counters.get(counter, 1) <= 5 do
      IO.puts(:stderr, "logged #{level}: #{inspect(event.msg, limit: 20, printable_limit: 400)}")
    end
  end

  def log(_event, _config), do: :ok

  def count, do: :counters.get(:persistent_term.get({__MODULE__, :counter}), 1)
end

defmodule Drand.Bench.BurnIn do
  @moduledoc false
  alias Drand.{Beacon, Native, Verify, Watcher}
  alias Drand.Bench.{Data, LocalRelay}

  @mib 1_048_576

  # --- outcome bookkeeping --------------------------------------------------

  def setup_stats do
    counters = :counters.new(16, [:write_concurrency])
    :persistent_term.put({__MODULE__, :counters}, counters)

    :persistent_term.put(
      {__MODULE__, :latency},
      :ets.new(:burn_latency, [:duplicate_bag, :public, write_concurrency: true])
    )

    :persistent_term.put(
      {__MODULE__, :anomalies},
      :ets.new(:burn_anomalies, [:ordered_set, :public, write_concurrency: true])
    )
  end

  @slots %{
    verify_ok: 1,
    verify_rejected: 2,
    nif_fuzz: 3,
    fetch_ok: 4,
    fetch_all_failed: 5,
    watcher_started: 6,
    watcher_beacons: 7,
    watcher_missed: 8,
    stream_started: 9,
    anomalies: 10,
    loop_crashes: 11
  }

  def bump(name, n \\ 1),
    do: :counters.add(:persistent_term.get({__MODULE__, :counters}), @slots[name], n)

  def count(name), do: :counters.get(:persistent_term.get({__MODULE__, :counters}), @slots[name])
  def counts, do: Map.new(@slots, fn {name, _} -> {name, count(name)} end)

  def latency(kind, us), do: :ets.insert(:persistent_term.get({__MODULE__, :latency}), {kind, us})

  def take_latency(kind) do
    table = :persistent_term.get({__MODULE__, :latency})
    times = for {_, us} <- :ets.take(table, kind), do: us
    Data.percentiles(times)
  end

  def anomaly(what, got) do
    bump(:anomalies)
    table = :persistent_term.get({__MODULE__, :anomalies})

    if :ets.info(table, :size) < 20 do
      :ets.insert(
        table,
        {System.unique_integer([:monotonic]), what, inspect(got, limit: 12, printable_limit: 200)}
      )
    end
  end

  def anomalies, do: :ets.tab2list(:persistent_term.get({__MODULE__, :anomalies}))

  # --- loads ------------------------------------------------------------------

  # Runs `fun` in `n` loops until `stop_at`; a loop that crashes is counted.
  def loops(n, stop_at, fun) do
    for i <- 1..n do
      spawn_monitor(fn ->
        :rand.seed(:exsss, {i, System.unique_integer([:positive]), 7})
        loop(stop_at, fun)
      end)
    end
  end

  defp loop(stop_at, fun) do
    if System.monotonic_time(:millisecond) < stop_at do
      fun.()
      loop(stop_at, fun)
    end
  end

  def verify_inputs do
    genuine = Data.genuine()
    {List.to_tuple(genuine), length(genuine)}
  end

  def verify_once({genuine, n}) do
    {info, beacon} = elem(genuine, :rand.uniform(n) - 1)

    case :rand.uniform(10) do
      k when k <= 5 ->
        {us, result} = :timer.tc(fn -> Verify.verify(info, beacon) end)
        if :rand.uniform(20) == 1, do: latency(:verify, us)
        expect(:verify_ok, result == :ok, {:genuine, info.scheme, beacon.round}, result)

      k when k <= 7 ->
        sig = flip(beacon.signature)
        mutated = %{beacon | signature: sig, randomness: Beacon.randomness(sig)}
        rejected(Verify.verify(info, mutated), {:flipped_signature, info.scheme})

      8 ->
        rejected(
          Verify.verify(info, %{beacon | round: beacon.round + :rand.uniform(1000)}),
          :changed_round
        )

      9 when is_binary(beacon.previous_signature) ->
        rejected(
          Verify.verify(info, %{beacon | previous_signature: flip(beacon.previous_signature)}),
          :flipped_link
        )

      _ ->
        group = Enum.random([:g1, :g2, :g3])

        args =
          for _ <- 1..4,
              do: :crypto.strong_rand_bytes(Enum.random([0, 1, 32, 47, 48, 95, 96, 97, 192, 300]))

        result = apply(Native, :verify, [group | args])

        expect(
          :nif_fuzz,
          match?({:error, reason} when is_atom(reason), result),
          {:nif_fuzz, group},
          result
        )
    end
  end

  defp rejected(result, what),
    do: expect(:verify_rejected, match?({:error, _}, result), what, result)

  defp expect(counter, true, _what, _result), do: bump(counter)
  defp expect(_counter, false, what, result), do: anomaly(what, result)

  defp flip(bytes) do
    bit = :rand.uniform(bit_size(bytes)) - 1
    <<head::bitstring-size(^bit), b::1, tail::bitstring>> = bytes
    <<head::bitstring, 1 - b::1, tail::bitstring>>
  end

  # Relay lists and their weights: {weight, first relays, ends with a good relay?}
  def fetch_plans(local) do
    url = &LocalRelay.url(local, &1)
    refused = LocalRelay.refused_url()

    [
      {30, [url.("ok")], true},
      {6, [url.("badjson"), url.("ok")], true},
      {6, [url.("e500"), url.("ok")], true},
      {6, [refused, url.("ok")], true},
      {6, [url.("badsig"), url.("ok")], true},
      {6, [url.("close"), url.("ok")], true},
      {4, [url.("big"), url.("ok")], true},
      {2, [url.("interim"), url.("ok")], true},
      {1, [url.("slow"), url.("ok")], true},
      {1, [url.("hang"), url.("ok")], true},
      {4, [{url.("ok"), :v1}], true},
      {4, [url.("e500"), url.("badjson"), refused], false}
    ]
  end

  def fetch_inputs(local) do
    rounds = for {chain, beacons} <- Data.sweep_rounds(), b <- beacons, do: {chain, b.round}

    plans =
      for {weight, relays, good?} <- fetch_plans(local), _ <- 1..weight do
        {relays, good?}
      end

    {List.to_tuple(rounds), List.to_tuple(plans)}
  end

  def fetch_once({rounds, plans}) do
    {chain, round} = elem(rounds, :rand.uniform(tuple_size(rounds)) - 1)
    {relays, good?} = elem(plans, :rand.uniform(tuple_size(plans)) - 1)
    client = Data.client(chain, relays, timeout: 1_000)
    {us, result} = :timer.tc(fn -> Drand.get(client, round) end)

    case {good?, result} do
      {true, {:ok, %Beacon{round: ^round}}} ->
        if relays |> hd() |> is_binary() and length(relays) == 1, do: latency(:fetch, us)
        bump(:fetch_ok)

      {false, {:error, {:all_relays_failed, reasons}}} when length(reasons) == length(relays) ->
        bump(:fetch_all_failed)

      _ ->
        anomaly({:fetch, relays, round}, result)
    end
  end

  def watcher_once(client) do
    sig = :crypto.strong_rand_bytes(48)

    fetch =
      case :rand.uniform(4) do
        1 ->
          fn _round -> raise "burn-in fetch failure" end

        2 ->
          fn _round -> {:error, :burn_in} end

        _ ->
          fn round ->
            {:ok, %Beacon{round: round, signature: sig, randomness: Beacon.randomness(sig)}}
          end
      end

    opts = [
      client: client,
      fetch: fetch,
      every: Enum.random(1..3),
      delay: Enum.random(0..200),
      retry: 100
    ]

    life = Enum.random(0..4_000)

    case :rand.uniform(3) do
      1 ->
        # A subscriber that starts a linked watcher, reads for a while and
        # then exits normally or is killed.
        {pid, ref} =
          spawn_monitor(fn ->
            {:ok, _watcher} = Watcher.start_link(opts)
            bump(:watcher_started)
            read_messages(System.monotonic_time(:millisecond) + life)
          end)

        await_or_kill(pid, ref, life + 500, Enum.random([true, false]))

      _ ->
        # A stream consumer that takes a round, or is killed first.
        {pid, ref} =
          spawn_monitor(fn ->
            bump(:stream_started)
            Watcher.stream(client, Keyword.delete(opts, :client)) |> Enum.take(1)
          end)

        await_or_kill(pid, ref, life, true)
    end
  end

  defp read_messages(until) do
    wait = until - System.monotonic_time(:millisecond)

    receive do
      {:drand_beacon, _, _} ->
        bump(:watcher_beacons)
        read_messages(until)

      {:drand_missed, _, _, _} ->
        bump(:watcher_missed)
        read_messages(until)
    after
      max(wait, 0) -> :ok
    end
  end

  defp await_or_kill(pid, ref, wait, kill?) do
    receive do
      {:DOWN, ^ref, :process, ^pid, reason} when reason in [:normal, :killed] -> :ok
      {:DOWN, ^ref, :process, ^pid, reason} -> anomaly(:watcher_subscriber, reason)
    after
      wait ->
        if kill?, do: Process.exit(pid, :kill), else: send(pid, :stop)

        receive do
          {:DOWN, ^ref, :process, ^pid, _} -> :ok
        after
          10_000 -> anomaly(:watcher_subscriber_stuck, pid)
        end
    end
  end

  # --- sampling -----------------------------------------------------------------

  def sample(relay_os_pid) do
    processes = Process.list()

    watchers =
      Enum.count(processes, fn pid ->
        match?({Drand.Watcher, :init, 1}, :proc_lib.translate_initial_call(pid))
      end)

    mem = :erlang.memory()

    %{
      t: System.monotonic_time(:millisecond),
      total: mem[:total],
      processes_mem: mem[:processes],
      binary: mem[:binary],
      ets_mem: mem[:ets],
      rss: rss(System.pid()),
      relay_rss: rss(relay_os_pid),
      processes: length(processes),
      watchers: watchers,
      ports: length(Port.list()),
      ets: length(:ets.all()),
      atoms: :erlang.system_info(:atom_count),
      run_queue: :erlang.statistics(:total_run_queue_lengths_all)
    }
  end

  # Resident memory of an OS process, in bytes (0 once it has exited).
  defp rss(os_pid) do
    case System.cmd("ps", ["-o", "rss=", "-p", os_pid], stderr_to_stdout: true) do
      {out, 0} -> out |> String.trim() |> String.to_integer() |> Kernel.*(1024)
      _ -> 0
    end
  end

  # Starts bench/support/relay_server.exs as a separate OS process, attached
  # through a port. Closing the port closes its standard input, which stops it.
  def start_relay do
    mix = System.find_executable("mix") || raise "mix not found on PATH"
    script = Path.expand("support/relay_server.exs", __DIR__)

    port =
      Port.open({:spawn_executable, mix}, [
        :binary,
        :exit_status,
        {:line, 4096},
        args: ["run", "--no-start", script],
        cd: Path.expand("..", __DIR__)
      ])

    receive do
      {^port, {:data, {:eol, "drand-bench-relay port=" <> rest}}} ->
        [tcp, "os_pid=" <> os_pid] = String.split(rest, " ")
        {port, %{port: String.to_integer(tcp)}, os_pid}

      {^port, {:exit_status, status}} ->
        raise "relay server exited with #{status}"
    after
      120_000 -> raise "relay server did not start"
    end
  end

  # Closes the port and waits for the relay process to exit on its own.
  def stop_relay(port, os_pid) do
    Port.close(port)

    Enum.reduce_while(1..50, :running, fn _, _ ->
      Process.sleep(100)
      if rss(os_pid) == 0, do: {:halt, :stopped}, else: {:cont, :running}
    end)
  end

  def settle do
    for pid <- Process.list(), do: :erlang.garbage_collect(pid)
    Process.sleep(2_000)
    for pid <- Process.list(), do: :erlang.garbage_collect(pid)
  end

  def mib(bytes), do: Float.round(bytes / @mib, 1)
end

alias Drand.Bench.{BurnIn, Data, ErrorCounter, LocalRelay}

{opts, _} =
  OptionParser.parse!(System.argv(),
    strict: [seconds: :integer, warmup: :integer, every: :integer, out: :string]
  )

seconds = Keyword.get(opts, :seconds, 300)
warmup = Keyword.get(opts, :warmup, 20)
every = Keyword.get(opts, :every, 10)
dirty = :erlang.system_info(:dirty_cpu_schedulers_online)
verify_loops = dirty
fetch_loops = 32
watcher_loops = 16

:ok = :logger.add_handler(:burn_in_errors, ErrorCounter, %{level: :error})
BurnIn.setup_stats()
{relay_port, local, relay_os_pid} = BurnIn.start_relay()
verify_inputs = BurnIn.verify_inputs()
fetch_inputs = BurnIn.fetch_inputs(local)
watch_client = Data.client(Data.quicknet(), [LocalRelay.url(local, "ok")])

run_load = fn duration_s ->
  stop_at = System.monotonic_time(:millisecond) + duration_s * 1000

  BurnIn.loops(verify_loops, stop_at, fn -> BurnIn.verify_once(verify_inputs) end) ++
    BurnIn.loops(fetch_loops, stop_at, fn -> BurnIn.fetch_once(fetch_inputs) end) ++
    BurnIn.loops(watcher_loops, stop_at, fn -> BurnIn.watcher_once(watch_client) end)
end

await_loops = fn monitors ->
  for {pid, ref} <- monitors do
    receive do
      {:DOWN, ^ref, :process, ^pid, :normal} ->
        :ok

      {:DOWN, ^ref, :process, ^pid, reason} ->
        BurnIn.bump(:loop_crashes)
        IO.puts(:stderr, "load loop crashed: #{inspect(reason, limit: 12)}")
    end
  end
end

IO.puts(
  "burn-in: #{seconds}s after a #{warmup}s warm-up; #{verify_loops} verify, #{fetch_loops} fetch " <>
    "and #{watcher_loops} watcher loops; #{System.schedulers_online()} schedulers, OTP #{System.otp_release()}, " <>
    "Elixir #{System.version()}\n"
)

# Warm-up: every code path, pool and table exists before the baseline.
await_loops.(run_load.(warmup))
BurnIn.settle()
baseline = BurnIn.sample(relay_os_pid)
_ = BurnIn.take_latency(:verify)
_ = BurnIn.take_latency(:fetch)
warm_counts = BurnIn.counts()

header =
  "   t s   total MiB  binary MiB   RSS MiB  relay RSS   procs  watchers  ports  ets  atoms  runq" <>
    "   verify p50/p99 µs   fetch p50/p99 µs"

IO.puts(header)

row = fn s, start ->
  v = BurnIn.take_latency(:verify)
  f = BurnIn.take_latency(:fetch)
  pp = fn p -> if p.n == 0, do: "-", else: "#{p.p50}/#{p.p99}" end

  line =
    [
      String.pad_leading("#{div(s.t - start, 1000)}", 6),
      String.pad_leading("#{BurnIn.mib(s.total)}", 11),
      String.pad_leading("#{BurnIn.mib(s.binary)}", 11),
      String.pad_leading("#{BurnIn.mib(s.rss)}", 9),
      String.pad_leading("#{BurnIn.mib(s.relay_rss)}", 11),
      String.pad_leading("#{s.processes}", 8),
      String.pad_leading("#{s.watchers}", 9),
      String.pad_leading("#{s.ports}", 6),
      String.pad_leading("#{s.ets}", 4),
      String.pad_leading("#{s.atoms}", 6),
      String.pad_leading("#{s.run_queue}", 5),
      String.pad_leading(pp.(v), 20),
      String.pad_leading(pp.(f), 18)
    ]
    |> Enum.join()

  IO.puts(line)
  {Map.merge(s, %{verify: v, fetch: f}), line}
end

start = System.monotonic_time(:millisecond)
{_, baseline_line} = row.(baseline, start)
monitors = run_load.(seconds)

samples =
  Stream.unfold(1, fn i ->
    next = start + i * every * 1000

    if next > start + seconds * 1000 do
      nil
    else
      Process.sleep(max(next - System.monotonic_time(:millisecond), 0))
      {row.(BurnIn.sample(relay_os_pid), start), i + 1}
    end
  end)
  |> Enum.to_list()

await_loops.(monitors)
BurnIn.settle()
Process.sleep(5_000)
BurnIn.settle()
{final, final_line} = row.(BurnIn.sample(relay_os_pid), start)
relay_state = BurnIn.stop_relay(relay_port, relay_os_pid)

counts = Map.merge(BurnIn.counts(), warm_counts, fn _k, total, warm -> total - warm end)
load = Enum.map(samples, &elem(&1, 0))

# RSS drift while under load: the mean of the last quarter of samples against
# the mean of the second quarter (the first is still filling caches).
quarter = max(div(length(load), 4), 1)
mean = fn list -> Enum.sum(list) / max(length(list), 1) end
rss_q2 = load |> Enum.drop(quarter) |> Enum.take(quarter) |> Enum.map(& &1.rss) |> mean.()
rss_q4 = load |> Enum.take(-quarter) |> Enum.map(& &1.rss) |> mean.()
verify_p99 = for %{verify: %{p99: p}} <- load, do: p
first_p99 = verify_p99 |> Enum.take(quarter) |> mean.()
last_p99 = verify_p99 |> Enum.take(-quarter) |> mean.()

checks = [
  {"every result matched its input", counts.anomalies == 0, "#{counts.anomalies} anomalies"},
  {"no load loop crashed", counts.loop_crashes == 0, "#{counts.loop_crashes} crashes"},
  {"nothing logged at error level", ErrorCounter.count() == 0, "#{ErrorCounter.count()} errors"},
  {"no watcher left running", final.watchers == 0, "#{final.watchers} watchers"},
  {"processes back to baseline (+5)", final.processes - baseline.processes <= 5,
   "#{baseline.processes} -> #{final.processes}"},
  {"sockets back to baseline (+50, the pool)", final.ports - baseline.ports <= 50,
   "#{baseline.ports} -> #{final.ports}"},
  {"ETS tables back to baseline (+2)", final.ets - baseline.ets <= 2,
   "#{baseline.ets} -> #{final.ets}"},
  {"no atom growth (+50)", final.atoms - baseline.atoms <= 50,
   "#{baseline.atoms} -> #{final.atoms}"},
  {"binary memory back to baseline (+32 MiB)", final.binary - baseline.binary <= 32 * 1_048_576,
   "#{BurnIn.mib(baseline.binary)} -> #{BurnIn.mib(final.binary)} MiB"},
  {"BEAM memory back to baseline (+64 MiB)", final.total - baseline.total <= 64 * 1_048_576,
   "#{BurnIn.mib(baseline.total)} -> #{BurnIn.mib(final.total)} MiB"},
  {"RSS flat under load (+64 MiB, 2nd to 4th quarter)", rss_q4 - rss_q2 <= 64 * 1_048_576,
   "#{BurnIn.mib(rss_q2)} -> #{BurnIn.mib(rss_q4)} MiB"},
  {"relay process stopped cleanly", relay_state == :stopped, "#{relay_state}"},
  {"verify p99 not degrading (4th quarter <= 3x 1st)", last_p99 <= 3 * first_p99 + 500,
   "#{round(first_p99)} -> #{round(last_p99)} µs"}
]

totals =
  "verify ok #{counts.verify_ok}, rejected #{counts.verify_rejected}, NIF fuzz #{counts.nif_fuzz}; " <>
    "fetch ok #{counts.fetch_ok}, all relays failed (expected) #{counts.fetch_all_failed}; " <>
    "watchers #{counts.watcher_started}, streams #{counts.stream_started}, " <>
    "beacons delivered #{counts.watcher_beacons}, missed #{counts.watcher_missed}"

IO.puts("\nafter #{seconds}s: #{totals}\n")

for {label, ok?, detail} <- checks do
  IO.puts("#{if ok?, do: "PASS", else: "FAIL"}  #{String.pad_trailing(label, 52)} #{detail}")
end

for {_, what, got} <- BurnIn.anomalies(), do: IO.puts("anomaly: #{inspect(what)} -> #{got}")

failed = Enum.reject(checks, fn {_, ok?, _} -> ok? end)

if path = opts[:out] do
  File.mkdir_p!(Path.dirname(path))

  File.write!(path, """
  # drand-ex burn-in

  #{seconds}s after a #{warmup}s warm-up, sampled every #{every}s. #{verify_loops} verify,
  #{fetch_loops} fetch and #{watcher_loops} watcher loops; #{System.schedulers_online()} schedulers,
  OTP #{System.otp_release()}, Elixir #{System.version()}.

  #{totals}

  ```
  #{header}
  #{baseline_line}   (baseline, after warm-up)
  #{Enum.map_join(samples, "\n", &elem(&1, 1))}
  #{final_line}   (after the load stopped)
  ```

  | Check | Result | Detail |
  |---|---|---|
  #{Enum.map_join(checks, "\n", fn {label, ok?, detail} -> "| #{label} | #{if ok?, do: "pass", else: "FAIL"} | #{detail} |" end)}
  """)

  IO.puts("\nreport written to #{path}")
end

if failed != [], do: System.halt(1)
