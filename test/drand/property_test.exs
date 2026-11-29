defmodule Drand.PropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Drand.{Beacon, Chains, Scheme, Verify}
  alias Drand.Test.Vectors

  @max_round 2 ** 64 - 1
  @latest_datetime 253_402_300_799

  @quick Vectors.live("mainnet-quicknet")["beacons"]
         |> List.last()
         |> Beacon.from_map()
         |> elem(1)
  @chained Vectors.live("mainnet-default")["beacons"]
           |> List.last()
           |> Beacon.from_map()
           |> elem(1)

  # The last round whose time DateTime can represent (9999-12-31T23:59:59Z).
  defp max_time_round(chain), do: div(@latest_datetime - chain.genesis_time, chain.period) + 1

  # Rounds from anywhere in 1..2^64-1, weighted towards the small ones live
  # chains have.
  defp any_round, do: one_of([positive_integer(), integer(1..@max_round)])

  property "round_time/2 and round_at/2 are inverse, and a round lasts one period" do
    check all chain <- member_of([Chains.quicknet(), Chains.default(), Chains.testnet_default()]),
              round <- one_of([positive_integer(), integer(1..max_time_round(chain))]),
              offset <- integer(0..(chain.period - 1)) do
      {:ok, time} = Drand.round_time(chain, round)
      assert Drand.round_at(chain, time) == round
      assert Drand.round_at(chain, DateTime.add(time, offset)) == round
    end
  end

  property "round_time/2 never raises for a round in 1..2^64-1" do
    check all chain <- member_of([Chains.quicknet(), Chains.default(), Chains.testnet_default()]),
              round <- any_round() do
      case Drand.round_time(chain, round) do
        {:ok, %DateTime{}} -> assert round <= max_time_round(chain)
        {:error, :out_of_range} -> assert round > max_time_round(chain)
      end
    end
  end

  property "flipping any bit of a valid signature makes it fail" do
    check all {beacon, chain} <-
                member_of([{@quick, Chains.quicknet()}, {@chained, Chains.default()}]),
              bit <- integer(0..(bit_size(beacon.signature) - 1)),
              max_runs: 200 do
      <<pre::bitstring-size(^bit), b::1, post::bitstring>> = beacon.signature
      sig = <<pre::bitstring, 1 - b::1, post::bitstring>>
      tampered = %{beacon | signature: sig, randomness: Beacon.randomness(sig)}
      assert {:error, _} = Verify.verify(chain, tampered)
    end
  end

  property "a valid signature fails for any other round, including its aliases mod 2^64" do
    check all round <-
                one_of([
                  any_round(),
                  map(positive_integer(), &(&1 * 2 ** 64 + @quick.round)),
                  map(positive_integer(), &(@quick.round - &1 * 2 ** 64))
                ]),
              round != @quick.round,
              max_runs: 200 do
      expected = if round in 1..@max_round, do: :verification_failed, else: :invalid_round
      assert Verify.verify(Chains.quicknet(), %{@quick | round: round}) == {:error, expected}
    end
  end

  property "a chained round fails with any other previous signature" do
    check all prev <- binary(length: 96), prev != @chained.previous_signature, max_runs: 50 do
      assert Verify.verify(Chains.default(), %{@chained | previous_signature: prev}) ==
               {:error, :verification_failed}
    end
  end

  property "no round past 2^64-1 parses or has a message" do
    check all round <- integer(1..@max_round),
              k <- positive_integer(),
              id <- member_of(Scheme.supported()) do
      {:ok, scheme} = Scheme.fetch(id)
      previous = if scheme.chained, do: :binary.copy(<<1>>, 96)

      assert {:ok, _} =
               Scheme.message(
                 scheme,
                 round,
                 if(round == 1 and previous, do: <<0::256>>, else: previous)
               )

      for alias <- [round + k * 2 ** 64, round - k * 2 ** 64] do
        assert Beacon.from_map(%{"round" => alias, "signature" => "00"}) ==
                 {:error, {:invalid_field, :round}}

        assert Scheme.message(scheme, alias, previous) == {:error, :invalid_round}
      end
    end
  end

  property "distinct rounds sign distinct messages" do
    {:ok, scheme} = Scheme.fetch("bls-unchained-g1-rfc9380")

    check all a <- any_round(), b <- any_round(), a != b do
      refute Scheme.message(scheme, a, nil) == Scheme.message(scheme, b, nil)
    end
  end
end
