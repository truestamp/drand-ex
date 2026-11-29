defmodule Drand.BeaconTest do
  use ExUnit.Case, async: true
  doctest Drand.Beacon

  alias Drand.Beacon
  import Drand.Test.Fixtures, only: [quicknet_round: 0]

  test "from_map/1 derives randomness and treats an empty previous signature as none" do
    assert {:ok, beacon} = Beacon.from_map(Map.put(quicknet_round(), "previous_signature", ""))
    assert beacon.previous_signature == nil
    assert beacon.randomness == :crypto.hash(:sha256, beacon.signature)
  end

  test "from_map/1 rejects randomness that is not the hash of the signature" do
    raw = Map.put(quicknet_round(), "randomness", String.duplicate("00", 32))
    assert Beacon.from_map(raw) == {:error, :randomness_mismatch}

    assert Beacon.from_map(%{raw | "randomness" => "nothex"}) ==
             {:error, {:invalid_field, :randomness}}
  end

  test "from_map/1 names the field it cannot read" do
    raw = quicknet_round()
    assert Beacon.from_map(%{raw | "round" => 0}) == {:error, {:invalid_field, :round}}
    assert Beacon.from_map(%{raw | "signature" => 12}) == {:error, {:invalid_field, :signature}}

    assert Beacon.from_map(Map.put(raw, "previous_signature", "xyz")) ==
             {:error, {:invalid_field, :previous_signature}}

    assert Beacon.from_map("round") == {:error, {:invalid_field, :beacon}}
  end

  test "from_map/1 accepts rounds up to 2^64-1 and nothing past it" do
    raw = quicknet_round()

    assert {:ok, %Beacon{round: 18_446_744_073_709_551_615}} =
             Beacon.from_map(%{raw | "round" => 2 ** 64 - 1})

    # A round past 2^64-1 would be signed as its value modulo 2^64, so a relay
    # could pass off an old round as a new one.
    for round <- [2 ** 64, 2 ** 64 + raw["round"], 10 ** 1000, -1, 1.5, "1", nil] do
      assert Beacon.from_map(%{raw | "round" => round}) == {:error, {:invalid_field, :round}},
             inspect(round)
    end
  end
end
