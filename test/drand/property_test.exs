defmodule Drand.PropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Drand.{Beacon, Chains, Verify}
  alias Drand.Test.Vectors

  @quick Vectors.live("mainnet-quicknet")["beacons"]
         |> List.last()
         |> Beacon.from_map()
         |> elem(1)
  @chained Vectors.live("mainnet-default")["beacons"]
           |> List.last()
           |> Beacon.from_map()
           |> elem(1)

  property "round_time/2 and round_at/2 are inverse, and a round lasts one period" do
    check all chain <- member_of([Chains.quicknet(), Chains.default(), Chains.testnet_default()]),
              round <- positive_integer(),
              offset <- integer(0..(chain.period - 1)) do
      time = Drand.round_time(chain, round)
      assert Drand.round_at(chain, time) == round
      assert Drand.round_at(chain, DateTime.add(time, offset)) == round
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

  property "a valid signature fails for any other round" do
    check all round <- positive_integer(), round != @quick.round, max_runs: 100 do
      assert Verify.verify(Chains.quicknet(), %{@quick | round: round}) ==
               {:error, :verification_failed}
    end
  end

  property "a chained round fails with any other previous signature" do
    check all prev <- binary(length: 96), prev != @chained.previous_signature, max_runs: 50 do
      assert Verify.verify(Chains.default(), %{@chained | previous_signature: prev}) ==
               {:error, :verification_failed}
    end
  end
end
