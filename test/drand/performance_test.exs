defmodule Drand.PerformanceTest do
  # Generous bounds on what a verification costs, and checks that oversized
  # input is refused before anything is hashed. For real numbers, run
  # `mix run bench/verify.exs` (see the README).
  #
  # Not async: the size-guard tests set global call trace patterns.
  use ExUnit.Case, async: false

  alias Drand.{Beacon, Chains, Native, Scheme, Verify}
  alias Drand.Test.Vectors

  # About 0.7 ms on a 16-core Apple silicon Mac; the bound leaves room for slow
  # CI machines.
  @mean_bound_ms 20
  @single_bound_ms 250
  @huge 16 * 1024 * 1024

  setup_all do
    beacon = fn name ->
      {:ok, beacon} = Vectors.live(name)["beacons"] |> List.last() |> Beacon.from_map()
      beacon
    end

    %{quick: beacon.("mainnet-quicknet"), chained: beacon.("mainnet-default")}
  end

  defp millis(fun) do
    {micros, result} = :timer.tc(fun)
    {micros / 1000, result}
  end

  # Runs `fun` in a fresh process with calls to :crypto.hash/2 traced, and
  # returns its result and the number of hashes it computed.
  defp hashes(fun) do
    parent = self()

    pid =
      spawn(fn ->
        receive do
          :go -> send(parent, {:done, self(), fun.()})
        end
      end)

    :erlang.trace(pid, true, [:call])
    :erlang.trace_pattern({:crypto, :hash, 2}, true, [:global])
    send(pid, :go)

    result =
      receive do
        {:done, ^pid, result} -> result
      end

    :erlang.trace_pattern({:crypto, :hash, 2}, false, [:global])
    {result, count_hashes(pid, 0)}
  end

  defp count_hashes(pid, n) do
    receive do
      {:trace, ^pid, :call, {:crypto, :hash, _}} -> count_hashes(pid, n + 1)
    after
      50 -> n
    end
  end

  test "one verification stays well under a generous bound", %{quick: quick, chained: chained} do
    for {chain, beacon} <- [{Chains.quicknet(), quick}, {Chains.default(), chained}] do
      # The first call loads the NIF's code paths.
      for _ <- 1..5, do: :ok = Verify.verify(chain, beacon)

      times = for _ <- 1..50, do: elem(millis(fn -> :ok = Verify.verify(chain, beacon) end), 0)
      mean = Enum.sum(times) / length(times)

      assert mean < @mean_bound_ms, "mean #{mean} ms for #{chain.beacon_id}"

      assert Enum.max(times) < @single_bound_ms,
             "max #{Enum.max(times)} ms for #{chain.beacon_id}"
    end
  end

  test "concurrent verifications all succeed and finish in bounded time", %{quick: quick} do
    {elapsed, results} =
      millis(fn ->
        1..256
        |> Task.async_stream(fn _ -> Verify.verify(Chains.quicknet(), quick) end,
          max_concurrency: 64
        )
        |> Enum.map(fn {:ok, result} -> result end)
      end)

    assert Enum.all?(results, &(&1 == :ok))
    assert elapsed < 256 * @mean_bound_ms
  end

  test "the traced harness sees the hashes a verification computes", %{quick: quick} do
    # The message digest and the randomness check: so a count of zero below
    # means the input was refused before either.
    assert hashes(fn -> Verify.verify(Chains.quicknet(), quick) end) == {:ok, 2}
  end

  test "oversized keys, signatures and previous signatures are refused before any hashing",
       %{quick: quick, chained: chained} do
    huge = :binary.copy(<<0xAB>>, @huge)
    {hash_ms, _} = millis(fn -> :crypto.hash(:sha256, huge) end)

    cases = [
      {:bad_signature, fn -> Verify.verify(Chains.quicknet(), %{quick | signature: huge}) end},
      {:bad_public_key, fn -> Verify.verify(%{Chains.quicknet() | public_key: huge}, quick) end},
      {:bad_signature, fn -> Verify.verify(Chains.default(), %{chained | signature: huge}) end},
      {:bad_previous_signature,
       fn -> Verify.verify(Chains.default(), %{chained | previous_signature: huge}) end},
      {:bad_previous_signature,
       fn ->
         {:ok, scheme} = Scheme.fetch("pedersen-bls-chained")
         Scheme.message(scheme, chained.round, huge)
       end}
    ]

    for {reason, fun} <- cases do
      assert hashes(fun) == {{:error, reason}, 0}
      {guard_ms, {:error, ^reason}} = millis(fun)
      assert guard_ms * 10 < hash_ms, "#{reason}: #{guard_ms} ms, hashing takes #{hash_ms} ms"
    end
  end

  test "the NIF refuses a malformed signature before hashing a huge message to the curve",
       %{quick: quick} do
    {:ok, scheme} = Scheme.fetch("bls-unchained-g1-rfc9380")
    message = :binary.copy(<<1>>, @huge)
    key = Chains.quicknet().public_key

    {full_ms, {:error, :verification_failed}} =
      millis(fn -> Native.verify(:g1, scheme.dst, key, message, quick.signature) end)

    for signature <- [<<1, 2, 3>>, :binary.copy(<<0>>, 48), quick.signature <> <<0>>] do
      {guard_ms, {:error, :bad_signature}} =
        millis(fn -> Native.verify(:g1, scheme.dst, key, message, signature) end)

      assert guard_ms * 10 < full_ms, "#{guard_ms} ms against #{full_ms} ms"
    end

    {guard_ms, {:error, :bad_public_key}} =
      millis(fn -> Native.verify(:g1, scheme.dst, <<1>>, message, quick.signature) end)

    assert guard_ms * 10 < full_ms
  end
end
