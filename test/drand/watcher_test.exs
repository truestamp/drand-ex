defmodule Drand.WatcherTest do
  use ExUnit.Case, async: true

  alias Drand.{Beacon, ChainInfo, Client, Watcher}

  # A chain with a one-second period whose genesis was a while ago, and a
  # fetch function standing in for the relays, so rounds arrive in real time
  # without the network.
  setup do
    genesis = System.os_time(:second) - 1000

    chain = %ChainInfo{
      public_key: <<>>,
      period: 1,
      genesis_time: genesis,
      genesis_seed: <<>>,
      chain_hash: <<0::256>>,
      scheme: "bls-unchained-g1-rfc9380"
    }

    %{client: %Client{chain: chain, relays: [%Drand.Relay{url: "https://unused.example"}]}}
  end

  defp beacon(round), do: %Beacon{round: round, signature: <<round>>, randomness: <<0::256>>}

  defp ok_fetch(test_pid) do
    fn round ->
      send(test_pid, {:fetched, round})
      {:ok, beacon(round)}
    end
  end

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

    {:ok, pid} =
      Watcher.start_link(
        client: client,
        subscriber: subscriber,
        delay: 0,
        fetch: ok_fetch(self())
      )

    ref = Process.monitor(pid)
    assert_receive {:relayed, _round}, 1_500
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_500
  end

  test "stream/2 yields rounds and stops its watcher when halted", %{client: client} do
    rounds =
      client
      |> Watcher.stream(delay: 0, fetch: ok_fetch(self()))
      |> Stream.take(2)
      |> Enum.map(& &1.round)

    assert [a, b] = rounds
    assert b == a + 1

    assert Enum.all?(Process.list(), fn p ->
             Process.info(p, :dictionary) |> watcher?() |> Kernel.not()
           end)
  end

  test "stream/2 skips missed rounds", %{client: client} do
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

  test "stream/2 leaves no messages behind when it halts", %{client: client} do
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

  test "without :fetch, fetches each round through the client", %{client: client} do
    routes = [respond: fn _url -> {:error, :down} end, notify: self()]
    client = %{client | transport: Drand.Test.Fixtures.StubTransport, transport_opts: routes}

    assert is_function(Watcher.stream(client), 2)
    {:ok, pid} = Watcher.start_link(client: client, delay: 0, retry: 5_000)
    assert_receive {:requested, "https://unused.example/v2/chains/" <> path}, 1_500
    assert path =~ ~r{/rounds/\d+$}
    assert_receive {:drand_missed, ^pid, _round, {:all_relays_failed, [{_, :down}]}}, 1_500
  end

  test "refuses a non-positive :every or :retry", %{client: client} do
    Process.flag(:trap_exit, true)

    assert {:error, {%ArgumentError{message: "every must be a positive integer, got: 0"}, _}} =
             Watcher.start_link(client: client, every: 0)

    assert {:error, {%ArgumentError{}, _}} = Watcher.start_link(client: client, retry: -1)
  end

  test "accepts GenServer options", %{client: client} do
    {:ok, pid} =
      Watcher.start_link(client: client, name: :drand_watcher_test, fetch: ok_fetch(self()))

    assert Process.whereis(:drand_watcher_test) == pid
  end

  defp watcher?({:dictionary, dict}),
    do: match?({Drand.Watcher, :init, 1}, dict[:"$initial_call"])

  defp watcher?(_), do: false
end
