# Shared by the Drand.Watcher test modules below, which are split up so that
# their real-time tests run in parallel.
defmodule Drand.WatcherTest.Helpers do
  @moduledoc false

  import ExUnit.Assertions

  alias Drand.{Beacon, ChainInfo, Client}

  # A chain with a one-second period whose genesis was a while ago, and fetch
  # functions standing in for the relays, so rounds arrive in real time
  # without the network.
  def setup_client(_context), do: %{client: client(System.os_time(:second) - 1000)}

  def client(genesis, period \\ 1) do
    chain = %ChainInfo{
      public_key: <<>>,
      period: period,
      genesis_time: genesis,
      genesis_seed: <<>>,
      chain_hash: <<0::256>>,
      scheme: "bls-unchained-g1-rfc9380"
    }

    %Client{chain: chain, relays: [%Drand.Relay{url: "https://unused.example"}]}
  end

  def beacon(round), do: %Beacon{round: round, signature: <<round>>, randomness: <<0::256>>}

  def ok_fetch(test_pid) do
    fn round ->
      send(test_pid, {:fetched, round})
      {:ok, beacon(round)}
    end
  end

  # A fetch that reports the watcher (it runs in the watcher process).
  def watcher_fetch(test_pid) do
    fn round ->
      send(test_pid, {:watcher, self()})
      {:ok, beacon(round)}
    end
  end

  # A wall clock for the watcher (its undocumented :clock option) that starts
  # `phase` milliseconds into a round, runs at real speed, and steps by
  # `shift.(ms)`, so a test can stand in for system sleep or an NTP step.
  def test_clock(client, phase) do
    period = client.chain.period * 1000
    real = System.os_time(:millisecond)
    offset = :atomics.new(1, signed: true)
    :atomics.put(offset, 1, phase - rem(real - client.chain.genesis_time * 1000, period))

    {fn -> System.os_time(:millisecond) + :atomics.get(offset, 1) end,
     &:atomics.add(offset, 1, &1)}
  end

  # The round produced at `ms`, and the time a round is produced, in ms.
  def round_at(client, ms),
    do: div(ms - client.chain.genesis_time * 1000, client.chain.period * 1000) + 1

  def due(client, round),
    do: (client.chain.genesis_time + (round - 1) * client.chain.period) * 1000

  # A fetch that, like a relay, has a round only once the clock says it is
  # produced.
  def relay_fetch(test_pid, client, now) do
    fn round ->
      send(test_pid, {:fetched, round})
      if round <= round_at(client, now.()), do: {:ok, beacon(round)}, else: {:error, :not_yet}
    end
  end

  # The rounds fetched so far, from the {:fetched, round} messages waiting.
  def fetched do
    {:messages, messages} = Process.info(self(), :messages)
    for {:fetched, round} <- messages, do: round
  end

  def beacons(pid, n, timeout) do
    for _ <- 1..n do
      assert_receive {:drand_beacon, ^pid, %Beacon{round: round}}, timeout
      round
    end
  end
end

defmodule Drand.WatcherTest do
  use ExUnit.Case, async: true

  import Drand.WatcherTest.Helpers

  alias Drand.{Beacon, Watcher}

  setup :setup_client

  test "delivers the current round, then each new round once and in order", %{client: client} do
    {:ok, pid} = Watcher.start_link(client: client, delay: 0, fetch: ok_fetch(self()))
    current = Drand.round_at(client)

    assert_receive {:drand_beacon, ^pid, %Beacon{round: first}}, 1_500
    assert first in [current, current + 1]
    assert_receive {:drand_beacon, ^pid, %Beacon{round: second}}, 1_500
    assert second == first + 1
  end

  test "with every: n, delivers only rounds divisible by n", %{client: client} do
    {:ok, pid} = Watcher.start_link(client: client, every: 2, delay: 0, fetch: ok_fetch(self()))

    assert_receive {:drand_beacon, ^pid, %Beacon{round: a}}, 2_500
    assert_receive {:drand_beacon, ^pid, %Beacon{round: b}}, 2_500
    assert rem(a, 2) == 0 and b == a + 2
  end

  test "retries a failed fetch while the round is still the newest", %{client: client} do
    test_pid = self()
    {:ok, attempts} = Agent.start_link(fn -> 0 end)

    # The first round delivered may already be most of a period old, so the
    # failure is staged on the second, fetched the moment it is due.
    fetch = fn round ->
      if Agent.get_and_update(attempts, &{&1, &1 + 1}) == 1 do
        send(test_pid, {:failed, round})
        {:error, :timeout}
      else
        {:ok, beacon(round)}
      end
    end

    {:ok, pid} = Watcher.start_link(client: client, delay: 0, retry: 100, fetch: fetch)
    assert_receive {:drand_beacon, ^pid, %Beacon{}}, 1_500
    assert_receive {:failed, round}, 1_500
    assert_receive {:drand_beacon, ^pid, %Beacon{round: ^round}}, 500
  end

  test "with a :delay near the period, still retries until the next round's fetch time", %{
    client: client
  } do
    test_pid = self()
    {:ok, attempts} = Agent.start_link(fn -> 0 end)

    # The second round is first fetched 0.8 s after it is due, so a retry
    # 0.5 s later lands after the next round is due but before that round is
    # fetched (also 0.8 s after its time): it is still worth making.
    fetch = fn round ->
      if Agent.get_and_update(attempts, &{&1, &1 + 1}) == 1 do
        send(test_pid, {:failed, round})
        {:error, :timeout}
      else
        {:ok, beacon(round)}
      end
    end

    {:ok, pid} = Watcher.start_link(client: client, delay: 800, retry: 500, fetch: fetch)
    assert_receive {:drand_beacon, ^pid, %Beacon{}}, 2_500
    assert_receive {:failed, round}, 2_500
    assert_receive {:drand_beacon, ^pid, %Beacon{round: ^round}}, 1_500
    refute_received {:drand_missed, ^pid, ^round, _}
  end

  test "reports a round it could not fetch before the next was due, then moves on", %{
    client: client
  } do
    {:ok, pid} =
      Watcher.start_link(client: client, delay: 0, retry: 600, fetch: fn _ -> {:error, :down} end)

    assert_receive {:drand_missed, ^pid, round, :down}, 2_500
    assert_receive {:drand_missed, ^pid, next, :down}, 2_500
    assert next > round
  end

  test "sends to :subscriber and stops when it exits", %{client: client} do
    test_pid = self()

    subscriber =
      spawn(fn ->
        receive do
          {:drand_beacon, _, beacon} -> send(test_pid, {:relayed, beacon.round})
        end
      end)

    # The watcher can stop before a monitor would be set up, so watch the
    # link start_link/1 made, which carries the real reason.
    Process.flag(:trap_exit, true)

    {:ok, pid} =
      Watcher.start_link(
        client: client,
        subscriber: subscriber,
        delay: 0,
        fetch: ok_fetch(self())
      )

    assert_receive {:relayed, _round}, 1_500
    assert_receive {:EXIT, ^pid, :normal}, 2_500
  end

  test "accepts GenServer options", %{client: client} do
    {:ok, pid} =
      Watcher.start_link(client: client, name: :drand_watcher_test, fetch: ok_fetch(self()))

    assert Process.whereis(:drand_watcher_test) == pid
  end

  describe "options" do
    test "an invalid option raises in the caller, before any process starts", %{client: client} do
      base = [client: client, delay: 0, fetch: ok_fetch(self())]

      for opts <- [
            [every: 0],
            [every: 2 ** 32],
            [every: 1.5],
            [retry: 99],
            [retry: -1],
            [retry: 1.5],
            [delay: -1],
            [delay: 1.5],
            [delay: :soon],
            [client: :nope],
            [client: client.chain],
            [client: put_in(client.chain.period, 0)],
            [client: put_in(client.chain.genesis_time, 2 ** 63)],
            [fetch: fn _, _ -> :x end],
            [fetch: :drand_get],
            [subscriber: "x"],
            [subscriber: nil],
            [subscriber: false],
            [clock: fn _ -> 0 end],
            [max_backlog: 0],
            [evry: 20]
          ] do
        assert_raise ArgumentError, fn -> Watcher.start_link(Keyword.merge(base, opts)) end
      end

      assert_raise ArgumentError, "every must be an integer in 1..4294967295, got: 0", fn ->
        Watcher.start_link(client: client, every: 0)
      end

      assert_raise ArgumentError, "retry must be an integer of at least 100, got: 99", fn ->
        Watcher.start_link(client: client, retry: 99)
      end

      assert_raise ArgumentError, "unknown option :evry", fn ->
        Watcher.start_link(client: client, evry: 20)
      end

      assert_raise ArgumentError, ~r/^client must be a Drand.Client.*got: nil$/, fn ->
        Watcher.start_link(fetch: ok_fetch(self()))
      end

      # A watcher started for any of these would have fetched by now.
      refute_receive {:fetched, _}, 100
    end

    test "accepts the floor of :retry and the ceiling of :every", %{client: client} do
      {:ok, _pid} = Watcher.start_link(client: client, retry: 100, fetch: ok_fetch(self()))

      # The first aligned round is 136 years away, far past the longest timer.
      {:ok, pid} = Watcher.start_link(client: client, every: 2 ** 32 - 1, fetch: ok_fetch(self()))
      assert %{target: 4_294_967_295} = :sys.get_state(pid)
      assert Process.alive?(pid)
    end

    test "starts even when the first round is past the range of any timer", %{client: client} do
      # The longest period and :every put the first round about 2^64 seconds
      # away, far past what Process.send_after/3 accepts, so the watcher must
      # wait in capped steps rather than set one timer for the whole wait.
      chain = %{client.chain | period: 2 ** 32 - 1}
      slow = %{client | chain: chain}

      {:ok, pid} = Watcher.start_link(client: slow, every: 2 ** 32 - 1, fetch: ok_fetch(self()))
      assert %{target: 4_294_967_295} = :sys.get_state(pid)
      assert Process.alive?(pid)
    end

    test "init/1 refuses invalid options too, for GenServer.start/2", %{client: client} do
      assert {:error, {:invalid_option, {:every, 0}}} =
               GenServer.start(Watcher, client: client, subscriber: self(), every: 0)

      assert {:error, {:invalid_option, {:subscriber, nil}}} =
               GenServer.start(Watcher, client: client)

      assert {:ok, pid} =
               GenServer.start(Watcher,
                 client: client,
                 subscriber: self(),
                 delay: 0,
                 fetch: ok_fetch(self())
               )

      assert_receive {:drand_beacon, ^pid, %Beacon{}}, 2_500
      GenServer.stop(pid)
    end

    test "without :fetch, refuses a chain whose scheme it cannot verify", %{client: client} do
      evmnet = put_in(client.chain.scheme, "bls-bn254-unchained-on-g1")

      assert {:error, {:unsupported_scheme, "bls-bn254-unchained-on-g1"}} =
               Watcher.start_link(client: evmnet)

      assert {:error, {:unsupported_scheme, _}} =
               GenServer.start(Watcher, client: evmnet, subscriber: self())

      assert_raise ArgumentError, ~r/unsupported scheme "bls-bn254-unchained-on-g1"/, fn ->
        Watcher.stream(evmnet)
      end

      # A custom :fetch is trusted to handle the scheme.
      {:ok, pid} = Watcher.start_link(client: evmnet, delay: 0, fetch: ok_fetch(self()))
      assert_receive {:drand_beacon, ^pid, %Beacon{}}, 1_500
    end
  end

  describe ":subscriber" do
    test "can be a registered name, and the watcher stops when it exits", %{client: client} do
      test_pid = self()
      name = :"drand_subscriber_#{System.unique_integer([:positive])}"

      subscriber =
        spawn(fn ->
          receive do
            {:drand_beacon, _, beacon} -> send(test_pid, {:relayed, beacon.round})
          end

          Process.sleep(:infinity)
        end)

      Process.register(subscriber, name)

      {:ok, pid} =
        Watcher.start_link(client: client, subscriber: name, delay: 0, fetch: ok_fetch(self()))

      ref = Process.monitor(pid)

      assert_receive {:relayed, _round}, 1_500
      Process.exit(subscriber, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
    end

    test "a name with nothing registered under it does not start a watcher", %{client: client} do
      assert :ignore = Watcher.start_link(client: client, subscriber: :drand_nobody_here)
    end

    test "a subscriber that has already exited stops the watcher at once", %{client: client} do
      subscriber = spawn(fn -> :ok end)
      ref = Process.monitor(subscriber)
      assert_receive {:DOWN, ^ref, _, _, _}

      # The watcher can exit before a monitor would be set up, so watch the
      # link start_link/1 made, which carries the real reason.
      Process.flag(:trap_exit, true)
      {:ok, pid} = Watcher.start_link(client: client, subscriber: subscriber, delay: 60_000)
      assert_receive {:EXIT, ^pid, :normal}, 1_000
    end
  end

  describe "supervision" do
    defmodule Forwarder do
      @moduledoc false
      # A registered subscriber that forwards what it receives to a test.
      def start_link(name, to) do
        pid = spawn_link(fn -> loop(to) end)
        Process.register(pid, name)
        {:ok, pid}
      end

      defp loop(to) do
        receive do
          message -> send(to, {:forwarded, self(), message})
        end

        loop(to)
      end
    end

    test "child_spec/1 requires :subscriber and is transient", %{client: client} do
      assert_raise ArgumentError, ~r/needs :subscriber/, fn ->
        Watcher.child_spec(client: client)
      end

      assert %{id: Watcher, restart: :transient, start: {Watcher, :start_link, [_]}} =
               Watcher.child_spec(client: client, subscriber: self())

      assert %{id: :quicknet} =
               Watcher.child_spec(client: client, subscriber: self(), name: :quicknet)
    end

    test "a subscriber that exits stops the watcher for good, not the supervisor", %{
      client: client
    } do
      subscriber = spawn(fn -> Process.sleep(:infinity) end)
      watcher = {Watcher, client: client, subscriber: subscriber, delay: 0, fetch: & &1}
      {:ok, sup} = Supervisor.start_link([watcher], strategy: :one_for_one)
      [{Watcher, pid, :worker, _}] = Supervisor.which_children(sup)
      ref = Process.monitor(pid)

      Process.exit(subscriber, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000

      # Not restarted, so no restart loop can use up the supervisor's
      # restart intensity (3 in 5 seconds), which used to stop it at once.
      Process.sleep(200)
      assert [{Watcher, :undefined, :worker, _}] = Supervisor.which_children(sup)
      assert Process.alive?(sup)
      Supervisor.stop(sup)
    end

    test "under :rest_for_one, a restarted subscriber gets rounds again", %{client: client} do
      name = :"drand_forwarder_#{System.unique_integer([:positive])}"

      children = [
        %{id: :consumer, start: {Forwarder, :start_link, [name, self()]}},
        {Watcher, client: client, subscriber: name, delay: 0, fetch: &{:ok, beacon(&1)}}
      ]

      {:ok, sup} = Supervisor.start_link(children, strategy: :rest_for_one)

      assert_receive {:forwarded, consumer, {:drand_beacon, watcher, %Beacon{}}}, 1_500
      Process.exit(consumer, :kill)

      assert_receive {:forwarded, new_consumer, {:drand_beacon, new_watcher, %Beacon{}}}, 2_500
      assert new_consumer != consumer and new_watcher != watcher
      assert Process.alive?(sup)
      Supervisor.stop(sup)
    end
  end

  describe "without :fetch" do
    test "fetches each round through the client", %{client: client} do
      routes = [respond: fn _url -> {:error, :down} end, notify: self()]
      client = %{client | transport: Drand.Test.Fixtures.StubTransport, transport_opts: routes}

      assert is_function(Watcher.stream(client), 2)
      {:ok, pid} = Watcher.start_link(client: client, delay: 0, retry: 5_000)
      assert_receive {:requested, "https://unused.example/v2/chains/" <> path}, 1_500
      assert path =~ ~r{/rounds/\d+$}
      assert_receive {:drand_missed, ^pid, _round, {:all_relays_failed, [{_, :down}]}}, 1_500
    end

    test "survives a transport that raises, and reports the round missed", %{client: client} do
      opts = [respond: fn _url -> raise "rate limiter bug" end]
      client = %{client | transport: Drand.Test.Fixtures.StubTransport, transport_opts: opts}

      {:ok, pid} = Watcher.start_link(client: client, delay: 0, retry: 5_000)

      assert_receive {:drand_missed, ^pid, _round,
                      {:all_relays_failed, [{_, {:transport_raised, %RuntimeError{}}}]}},
                     1_500

      assert Process.alive?(pid)
    end
  end

  describe "the client's transport options" do
    setup %{client: client} do
      secret = [req_options: [headers: [{"authorization", "Bearer s3cret-token"}]]]
      %{client: %{client | transport_opts: secret}}
    end

    test "are left out of :sys.get_status/1", %{client: client} do
      # The default :fetch closes over the client; no tick is due for a minute.
      {:ok, pid} = Watcher.start_link(client: client, delay: 60_000)
      {:status, ^pid, _module, items} = :sys.get_status(pid)

      assert :binary.match(:erlang.term_to_binary(items), "s3cret-token") == :nomatch
      assert :sys.get_state(pid).client.transport_opts == client.transport_opts
    end

    test "are left out of the crash report", %{client: client} do
      Process.flag(:trap_exit, true)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, pid} = Watcher.start_link(client: client, delay: 60_000)
          :sys.terminate(pid, :boom)
          assert_receive {:EXIT, ^pid, :boom}, 2_000
        end)

      assert log =~ "boom"
      assert log =~ "State:"
      refute log =~ "s3cret-token"
    end
  end
end

defmodule Drand.WatcherFetchTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Drand.WatcherTest.Helpers

  alias Drand.{Beacon, Watcher}

  setup :setup_client

  describe "a misbehaving :fetch" do
    test "costs a round, not the watcher or its caller", %{client: client} do
      cases = [
        {fn _ -> raise "boom" end, &match?({:fetch_raised, %RuntimeError{message: "boom"}}, &1)},
        {fn _ -> throw(:ball) end, &match?({:fetch_raised, {:throw, :ball}}, &1)},
        {fn _ -> exit(:timeout) end, &match?({:fetch_raised, {:exit, :timeout}}, &1)},
        {fn _ -> :ok end, &match?({:invalid_fetch_result, :ok}, &1)},
        {fn _ -> nil end, &match?({:invalid_fetch_result, nil}, &1)},
        {fn _ -> {:ok, :not_a_beacon} end,
         &match?({:invalid_fetch_result, {:ok, :not_a_beacon}}, &1)},
        {fn _ -> {:ok, String.duplicate("x", 4096)} end,
         &match?({:invalid_fetch_result, {:truncated, _}}, &1)},
        {fn _ -> raise String.duplicate("x", 5_000) end,
         &match?({:fetch_raised, {:truncated, _}}, &1)},
        {fn _ -> throw(String.duplicate("x", 5_000)) end,
         &match?({:fetch_raised, {:truncated, _}}, &1)},
        {fn _ -> {:ok, %{beacon(1) | round: String.duplicate("x", 5_000)}} end,
         &match?({:round_mismatch, expected: _, got: {:truncated, _}}, &1)}
      ]

      # This test process does not trap exits, so a crash would kill it.
      for {fetch, expected?} <- cases do
        {:ok, pid} = Watcher.start_link(client: client, delay: 0, retry: 5_000, fetch: fetch)
        assert_receive {:drand_missed, ^pid, _round, reason}, 1_500
        assert expected?.(reason), inspect(reason)
        assert Process.alive?(pid)
      end
    end

    test "a beacon for another round is reported missed, not delivered", %{client: client} do
      {:ok, pid} =
        Watcher.start_link(client: client, delay: 0, retry: 5_000, fetch: &{:ok, beacon(&1 - 1)})

      assert_receive {:drand_missed, ^pid, round, {:round_mismatch, expected: round, got: got}},
                     1_500

      assert got == round - 1
      refute_received {:drand_beacon, ^pid, _}
    end

    test "a stale beacon is never repeated", %{client: client} do
      {:ok, pid} =
        Watcher.start_link(
          client: client,
          delay: 0,
          retry: 5_000,
          fetch: fn _ -> {:ok, beacon(7)} end
        )

      assert_receive {:drand_missed, ^pid, _, {:round_mismatch, expected: _, got: 7}}, 1_500
      assert_receive {:drand_missed, ^pid, _, {:round_mismatch, expected: _, got: 7}}, 1_500
      refute_received {:drand_beacon, ^pid, _}
    end

    test "a fetch that raises once is retried, and the round delivered", %{client: client} do
      {now, _shift} = test_clock(client, 50)
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      fetch = fn round ->
        if Agent.get_and_update(calls, &{&1, &1 + 1}) == 0, do: raise("flaky")
        {:ok, beacon(round)}
      end

      {:ok, pid} =
        Watcher.start_link(client: client, delay: 0, retry: 100, clock: now, fetch: fetch)

      round = round_at(client, now.())
      assert_receive {:drand_beacon, ^pid, %Beacon{round: ^round}}, 1_000
      refute_received {:drand_missed, ^pid, _, _}
    end

    test "stray messages are ignored", %{client: client} do
      {:ok, pid} = Watcher.start_link(client: client, delay: 0, fetch: ok_fetch(self()))
      assert_receive {:drand_beacon, ^pid, _}, 1_500

      send(pid, :stray)
      send(pid, {make_ref(), :late_reply})
      send(pid, {:tick, make_ref()})

      assert_receive {:drand_beacon, ^pid, _}, 1_500
      assert Process.alive?(pid)
    end

    property "no fetch result can crash the watcher", %{client: client} do
      check all result <- term(), max_runs: 25 do
        {:ok, pid} =
          Watcher.start_link(client: client, delay: 0, retry: 5_000, fetch: fn _ -> result end)

        assert_receive {:drand_missed, ^pid, _round, _reason}, 1_500
        assert Process.alive?(pid)
        Process.unlink(pid)
        Process.exit(pid, :kill)
      end
    end
  end
end

defmodule Drand.WatcherClockTest do
  use ExUnit.Case, async: true

  import Drand.WatcherTest.Helpers

  alias Drand.{Beacon, Watcher}

  setup :setup_client

  describe "the clock" do
    test "after a late tick, delivers the newest round, not the one it had planned", %{
      client: client
    } do
      {now, shift} = test_clock(client, 100)
      fetch = relay_fetch(self(), client, now)
      {:ok, pid} = Watcher.start_link(client: client, delay: 0, clock: now, fetch: fetch)
      [first] = beacons(pid, 1, 1_000)

      # The machine sleeps for five periods while the timer for first + 1 is
      # pending; the timer runs on monotonic time, so it fires late.
      shift.(5_000)

      [next, after_next] = beacons(pid, 2, 2_500)
      assert next >= first + 5
      assert after_next == next + 1
      refute Enum.any?(fetched(), &(&1 in (first + 1)..(first + 4)))
    end

    test "after a late tick with every: n, the round delivered is aligned", %{client: client} do
      {now, shift} = test_clock(client, 100)
      fetch = relay_fetch(self(), client, now)

      {:ok, pid} =
        Watcher.start_link(client: client, every: 2, delay: 0, clock: now, fetch: fetch)

      [first] = beacons(pid, 1, 2_500)
      shift.(6_000)

      [next] = beacons(pid, 1, 3_000)
      assert rem(next, 2) == 0 and next >= first + 6
    end

    test "a clock stepping back neither repeats nor reorders rounds", %{client: client} do
      {now, shift} = test_clock(client, 100)
      fetch = relay_fetch(self(), client, now)
      {:ok, pid} = Watcher.start_link(client: client, delay: 0, clock: now, fetch: fetch)
      [first] = beacons(pid, 1, 1_000)
      assert_received {:fetched, ^first}

      shift.(-1_500)

      assert beacons(pid, 2, 3_500) == [first + 1, first + 2]
      refute Enum.any?(fetched(), &(&1 <= first))
    end

    test "an attempt that failed is reported missed when a late tick supersedes it", %{
      client: client
    } do
      test_pid = self()
      {now, shift} = test_clock(client, 50)
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      fetch = fn round ->
        if Agent.get_and_update(calls, &{&1, &1 + 1}) == 0 do
          send(test_pid, {:failed, round})
          {:error, :down}
        else
          {:ok, beacon(round)}
        end
      end

      {:ok, pid} =
        Watcher.start_link(client: client, delay: 0, retry: 300, clock: now, fetch: fetch)

      assert_receive {:failed, round}, 1_000

      # The retry is pending when the clock jumps three periods.
      Process.sleep(100)
      shift.(3_000)

      assert_receive {:drand_missed, ^pid, ^round, :down}, 1_000
      assert [next] = beacons(pid, 1, 1_000)
      assert next >= round + 3
    end

    test "a failure that was retried successfully is not reported when a late tick supersedes the next round",
         %{client: client} do
      test_pid = self()
      {now, shift} = test_clock(client, 50)
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      fetch = fn round ->
        if Agent.get_and_update(calls, &{&1, &1 + 1}) == 0 do
          send(test_pid, {:failed, round})
          {:error, :down}
        else
          {:ok, beacon(round)}
        end
      end

      {:ok, pid} =
        Watcher.start_link(client: client, delay: 0, retry: 300, clock: now, fetch: fetch)

      assert_receive {:failed, round}, 1_000
      assert beacons(pid, 1, 1_000) == [round]

      # The timer for round + 1 is pending when the clock jumps three periods.
      shift.(3_000)

      assert [next] = beacons(pid, 1, 1_500)
      assert next >= round + 3
      refute_received {:drand_missed, ^pid, _, _}
    end
  end
end

defmodule Drand.WatcherTimingTest do
  use ExUnit.Case, async: true

  import Drand.WatcherTest.Helpers

  alias Drand.{Beacon, Watcher}

  setup :setup_client

  describe "timing" do
    test "a slow fetch moves on to the next round, not past it", %{client: client} do
      {now, _shift} = test_clock(client, 100)
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      # The second fetch returns 1.3 periods late, after the third round is
      # due. Measured from that moment, the third round is already current,
      # and it must still be delivered (seen live on a relay with about 1 s of
      # latency, where the old watcher skipped it).
      fetch = fn round ->
        if Agent.get_and_update(calls, &{&1, &1 + 1}) == 1, do: Process.sleep(1_300)
        {:ok, beacon(round)}
      end

      {:ok, pid} = Watcher.start_link(client: client, delay: 0, clock: now, fetch: fetch)
      [first, second, third] = beacons(pid, 3, 3_000)
      assert [second, third] == [first + 1, first + 2]
    end

    test "a fetch slower than two periods skips the passed rounds, not replays them", %{
      client: client
    } do
      {now, _shift} = test_clock(client, 100)
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      fetch = fn round ->
        if Agent.get_and_update(calls, &{&1, &1 + 1}) == 1, do: Process.sleep(2_300)
        {:ok, beacon(round)}
      end

      {:ok, pid} = Watcher.start_link(client: client, delay: 0, clock: now, fetch: fetch)
      [first, second, third] = beacons(pid, 3, 4_000)
      assert second == first + 1
      assert third == first + 3
    end

    test "a :delay longer than the period still delivers every round", %{client: client} do
      # The delay must be at least two periods: below that, the newest round
      # measured at now and at now - delay give the same next round.
      {:ok, pid} = Watcher.start_link(client: client, delay: 2_500, fetch: ok_fetch(self()))
      [a, b, c] = beacons(pid, 3, 5_000)
      assert [b, c] == [a + 1, a + 2]
    end

    test "waits :delay after a round's time before fetching it", %{client: client} do
      test_pid = self()
      {now, _shift} = test_clock(client, 100)

      fetch = fn round ->
        send(test_pid, {:fetched, round, now.()})
        {:ok, beacon(round)}
      end

      {:ok, _pid} = Watcher.start_link(client: client, delay: 700, clock: now, fetch: fetch)

      for _ <- 1..2 do
        assert_receive {:fetched, round, at}, 2_000
        assert at - due(client, round) >= 700
      end
    end

    test "retries no faster than :retry, and only while the round is the newest", %{
      client: client
    } do
      test_pid = self()
      {now, _shift} = test_clock(client, 0)

      fetch = fn round ->
        send(test_pid, {:attempt, round})
        {:error, :down}
      end

      {:ok, pid} =
        Watcher.start_link(client: client, delay: 0, retry: 100, clock: now, fetch: fetch)

      assert_receive {:drand_missed, ^pid, round, :down}, 1_500
      attempts = for {:attempt, ^round} <- Process.info(self(), :messages) |> elem(1), do: round
      assert length(attempts) in 2..10
    end

    test "before genesis, waits for round 1" do
      client = client(System.os_time(:second) + 1)
      {:ok, pid} = Watcher.start_link(client: client, delay: 0, fetch: ok_fetch(self()))

      # Round 1 is the first round fetched and delivered: there is no round 0.
      assert beacons(pid, 1, 2_500) == [1]
      assert_received {:fetched, 1}
      refute_received {:fetched, 0}
    end

    test "waits 500 ms after a round's time by default", %{client: client} do
      test_pid = self()
      {now, _shift} = test_clock(client, 100)

      fetch = fn round ->
        send(test_pid, {:fetched, round, now.()})
        {:ok, beacon(round)}
      end

      {:ok, _pid} = Watcher.start_link(client: client, clock: now, fetch: fetch)

      # Started 100 ms into the current round, so it waits about 400 ms more.
      assert_receive {:fetched, round, at}, 2_000
      assert at - due(client, round) >= 500
    end

    test "fetches the current round at once, also when aligned with every: n" do
      client = client(System.os_time(:second) - 15, 30)
      {:ok, pid} = Watcher.start_link(client: client, delay: 0, fetch: ok_fetch(self()))
      assert_receive {:drand_beacon, ^pid, %Beacon{round: 1}}, 1_000

      client = client(System.os_time(:second) - 75, 30)
      {:ok, pid} = Watcher.start_link(client: client, every: 3, delay: 0, fetch: ok_fetch(self()))
      assert_receive {:drand_beacon, ^pid, %Beacon{round: 3}}, 1_000
    end
  end
end

defmodule Drand.WatcherStreamTest do
  use ExUnit.Case, async: true

  import Drand.WatcherTest.Helpers

  alias Drand.{Beacon, Watcher}

  setup :setup_client

  describe "stream/2" do
    test "yields rounds and stops its watcher when halted", %{client: client} do
      test_pid = self()

      fetch = watcher_fetch(test_pid)

      rounds =
        client |> Watcher.stream(delay: 0, fetch: fetch) |> Stream.take(2) |> Enum.map(& &1.round)

      assert [a, b] = rounds
      assert b == a + 1
      assert_received {:watcher, watcher}
      refute Process.alive?(watcher)
    end

    test "skips missed rounds", %{client: client} do
      test_pid = self()
      {:ok, first} = Agent.start_link(fn -> nil end)

      # Every attempt at the first round fails, so it is always reported missed.
      fetch = fn round ->
        case Agent.get_and_update(first, fn f -> {f || round, f || round} end) do
          ^round ->
            send(test_pid, {:failing, round})
            {:error, :down}

          _ ->
            {:ok, beacon(round)}
        end
      end

      assert [%Beacon{round: delivered}] =
               client |> Watcher.stream(delay: 0, retry: 200, fetch: fetch) |> Enum.take(1)

      assert_received {:failing, missed}
      assert delivered > missed
    end

    test "leaves no messages behind when it halts", %{client: client} do
      test_pid = self()

      # Each fetch also drops a stray beacon and a stray miss in the consumer's
      # mailbox, standing in for messages sent while the stream was halting.
      fetch = fn round ->
        send(test_pid, {:drand_beacon, self(), beacon(0)})
        send(test_pid, {:drand_missed, self(), 0, :stray})
        {:ok, beacon(round)}
      end

      assert [%Beacon{}] = client |> Watcher.stream(delay: 0, fetch: fetch) |> Enum.take(1)
      refute_received {:drand_beacon, _, _}
      refute_received {:drand_missed, _, _, _}
    end

    test "leaves no exit signal behind for a consumer that traps exits", %{client: client} do
      Process.flag(:trap_exit, true)

      assert [%Beacon{}] =
               client |> Watcher.stream(delay: 0, fetch: &{:ok, beacon(&1)}) |> Enum.take(1)

      refute_receive {:EXIT, _, _}, 200
    end

    test "exits a consumer that traps exits when its watcher dies", %{client: client} do
      test_pid = self()

      consumer =
        spawn(fn ->
          Process.flag(:trap_exit, true)
          fetch = watcher_fetch(test_pid)
          stream = Watcher.stream(client, delay: 0, fetch: fetch)
          send(test_pid, {:result, catch_exit(Enum.take(stream, 1_000))})
        end)

      assert_receive {:watcher, watcher}, 1_500
      Process.exit(watcher, :boom)
      assert_receive {:result, {:watcher_down, :boom}}, 500
      refute Process.alive?(consumer)
    end

    test "exits a consumer that does not trap exits with {:watcher_down, reason}", %{
      client: client
    } do
      test_pid = self()

      {consumer, ref} =
        spawn_monitor(fn ->
          stream = Watcher.stream(client, delay: 0, fetch: watcher_fetch(test_pid))
          send(test_pid, {:result, catch_exit(Enum.take(stream, 1_000))})
          exit({:watcher_down, :caught})
        end)

      assert_receive {:watcher, watcher}, 1_500
      Process.exit(watcher, :boom)
      assert_receive {:result, {:watcher_down, :boom}}, 500
      assert_receive {:DOWN, ^ref, :process, ^consumer, {:watcher_down, :caught}}, 500
    end

    test "stops its watcher when the consumer exits", %{client: client} do
      test_pid = self()

      consumer =
        spawn(fn ->
          client |> Watcher.stream(delay: 0, fetch: watcher_fetch(test_pid)) |> Enum.take(1_000)
        end)

      assert_receive {:watcher, watcher}, 1_500
      ref = Process.monitor(watcher)
      Process.exit(consumer, :kill)
      assert_receive {:DOWN, ^ref, :process, ^watcher, :normal}, 1_500
    end

    test "halts when its watcher stops normally", %{client: client} do
      test_pid = self()
      fetch = watcher_fetch(test_pid)

      task =
        Task.async(fn -> client |> Watcher.stream(delay: 0, fetch: fetch) |> Enum.to_list() end)

      assert_receive {:watcher, watcher}, 1_500
      GenServer.stop(watcher)
      assert [%Beacon{} | _] = Task.await(task, 1_000)
    end

    test "halts cleanly after its watcher has already died", %{client: client} do
      Process.flag(:trap_exit, true)
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      # A fetch that raises is contained, so the second one kills the watcher
      # outright while the consumer is still busy with the first round.
      fetch = fn round ->
        if Agent.get_and_update(calls, &{&1, &1 + 1}) == 1, do: Process.exit(self(), :kill)
        {:ok, beacon(round)}
      end

      result =
        client
        |> Watcher.stream(delay: 0, fetch: fetch)
        |> Stream.each(fn _ -> Process.sleep(1_500) end)
        |> Enum.take(1)

      assert [%Beacon{}] = result
      refute_received {:EXIT, _, _}
    end

    test "halts without waiting for a fetch in progress", %{client: client} do
      test_pid = self()
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      fetch = fn round ->
        send(test_pid, {:watcher, self()})
        if Agent.get_and_update(calls, &{&1, &1 + 1}) == 1, do: Process.sleep(5_000)
        {:ok, beacon(round)}
      end

      {micros, [%Beacon{}]} =
        :timer.tc(fn ->
          client
          |> Watcher.stream(delay: 0, fetch: fetch)
          |> Stream.each(fn _ -> Process.sleep(1_500) end)
          |> Enum.take(1)
        end)

      assert micros < 2_500_000
      assert_received {:watcher, watcher}
      refute Process.alive?(watcher)
    end

    test "checks its options when built, not when enumerated", %{client: client} do
      for opts <- [
            [subscriber: self()],
            [name: :drand_stream],
            [client: client],
            [timeout: 5_000],
            [every: 0],
            [delay: -1]
          ] do
        assert_raise ArgumentError, fn -> Watcher.stream(client, opts) end
      end

      assert_raise ArgumentError, "stream/2 does not take [:name]", fn ->
        Watcher.stream(client, name: :drand_stream)
      end

      # Stream.zip used to start the first stream's watcher and leak it when
      # the second failed to start.
      assert_raise ArgumentError, fn ->
        Stream.zip(
          Watcher.stream(client, delay: 0, fetch: ok_fetch(self())),
          Watcher.stream(client, every: 0)
        )
      end

      refute_receive {:fetched, _}, 300
    end

    test "an abandoned stream stops its watcher once the consumer's mailbox backs up", %{
      client: client
    } do
      test_pid = self()
      fetch = watcher_fetch(test_pid)
      stream = Watcher.stream(client, delay: 0, max_backlog: 3, fetch: fetch)

      # Suspend after the first round and drop the continuation, so the
      # stream's cleanup never runs.
      assert {:suspended, [%Beacon{}], _continuation} =
               Enumerable.reduce(stream, {:cont, []}, fn beacon, acc ->
                 {:suspend, [beacon | acc]}
               end)

      assert_received {:watcher, watcher}
      ref = Process.monitor(watcher)
      # Slow CI runners have taken just over 3 s here.
      assert_receive {:DOWN, ^ref, :process, ^watcher, :normal}, 10_000
    end

    test "caps the backlog at 1_000 by default", %{client: client} do
      stream = Watcher.stream(client, delay: 0, fetch: watcher_fetch(self()))

      assert {:suspended, [%Beacon{}], _continuation} =
               Enumerable.reduce(stream, {:cont, []}, fn beacon, acc ->
                 {:suspend, [beacon | acc]}
               end)

      assert_received {:watcher, watcher}
      assert {_unread, 1_000} = :sys.get_state(watcher).backlog
      Process.exit(watcher, :kill)
    end

    test "counts only its own unread messages, not the rest of the mailbox", %{client: client} do
      consumer = self()
      for n <- 1..10, do: send(consumer, {:unrelated, n})
      trickle = spawn_link(fn -> trickle(consumer) end)

      rounds =
        client
        |> Watcher.stream(delay: 0, max_backlog: 3, fetch: &{:ok, beacon(&1)})
        |> Enum.take(3)
        |> Enum.map(& &1.round)

      Process.unlink(trickle)
      Process.exit(trickle, :kill)
      assert [a, b, c] = rounds
      assert [b, c] == [a + 1, a + 2]
    end
  end

  defp trickle(pid) do
    send(pid, :unrelated)
    Process.sleep(50)
    trickle(pid)
  end
end

defmodule Drand.WatcherPropertyTest do
  # Properties over random schedules: clock steps while a watcher runs, and
  # subscribers and watchers dying under a supervisor. Each run takes real
  # time, so the run counts are small.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Drand.WatcherTest.Helpers

  alias Drand.{Beacon, Watcher}
  alias Drand.WatcherTest.Forwarder

  defp drain(pid) do
    receive do
      {:drand_beacon, ^pid, %Beacon{round: round}} -> [{:beacon, round} | drain(pid)]
      {:drand_missed, ^pid, round, _reason} -> [{:missed, round} | drain(pid)]
      {:fetched, round} -> [{:fetched, round} | drain(pid)]
    after
      0 -> []
    end
  end

  property "delivered rounds strictly increase and fetches never go back, whatever the clock does" do
    check all steps <- list_of(tuple({integer(50..400), integer(-1_500..4_000)}), max_length: 3),
              every <- member_of([1, 2]),
              max_runs: 3 do
      client = client(System.os_time(:second) - 1000)
      {now, shift} = test_clock(client, 100)
      fetch = relay_fetch(self(), client, now)

      {:ok, pid} =
        Watcher.start_link(
          client: client,
          every: every,
          delay: 0,
          retry: 100,
          clock: now,
          fetch: fetch
        )

      assert_receive {:drand_beacon, ^pid, %Beacon{round: first}}, 2_500

      for {wait, step} <- steps do
        Process.sleep(wait)
        shift.(step)
      end

      Process.sleep(1_100)
      :ok = GenServer.stop(pid)
      events = drain(pid)

      delivered = [first | for({:beacon, round} <- events, do: round)]
      fetched = for {:fetched, round} <- events, do: round
      settled = for {kind, round} <- events, kind in [:beacon, :missed], do: round

      assert delivered == Enum.uniq(Enum.sort(delivered))
      assert Enum.all?(delivered, &(rem(&1, every) == 0))
      assert fetched == Enum.sort(fetched)
      assert settled == Enum.uniq(Enum.sort(settled))
      refute Enum.any?(settled, &(&1 <= first))
    end
  end

  property "subscribers and watchers dying never stop the supervisor or start a restart loop" do
    check all actions <-
                list_of(member_of([:kill, :shutdown, :kill_watcher]),
                  min_length: 1,
                  max_length: 4
                ),
              max_runs: 4 do
      client = client(System.os_time(:second) - 1000)
      name = :"drand_forwarder_#{System.unique_integer([:positive])}"

      children = [
        %{id: :consumer, start: {Forwarder, :start_link, [name, self()]}},
        {Watcher, client: client, subscriber: name, delay: 0, fetch: &{:ok, beacon(&1)}}
      ]

      {:ok, sup} =
        Supervisor.start_link(children, strategy: :rest_for_one, max_restarts: 10, max_seconds: 5)

      first = next_delivery(nil, nil)

      watchers =
        Enum.reduce(actions, [first], fn action, [{consumer, watcher} | _] = seen ->
          case action do
            :kill_watcher -> Process.exit(watcher, :kill)
            reason -> Process.exit(consumer, reason)
          end

          [next_delivery(consumer, watcher) | seen]
        end)

      Process.sleep(200)
      assert Process.alive?(sup)
      Supervisor.stop(sup)

      # One watcher per start, the original and one for each death, counting
      # every watcher that delivered anything: none kept restarting on its own.
      delivered_by =
        for({:forwarded, _, {:drand_beacon, watcher, _}} <- mailbox(), do: watcher) ++
          Enum.map(watchers, &elem(&1, 1))

      assert delivered_by |> Enum.uniq() |> length() == length(actions) + 1
    end
  end

  defp mailbox do
    receive do
      message -> [message | mailbox()]
    after
      0 -> []
    end
  end

  # Waits for a round forwarded by a consumer through a watcher, both other
  # than the ones given (one of which was just stopped).
  defp next_delivery(old_consumer, old_watcher) do
    receive do
      {:forwarded, consumer, {:drand_beacon, watcher, %Beacon{}}}
      when consumer != old_consumer or watcher != old_watcher ->
        if old_consumer == nil or watcher != old_watcher,
          do: {consumer, watcher},
          else: next_delivery(old_consumer, old_watcher)
    after
      3_000 -> flunk("no round delivered after a restart")
    end
  end
end
