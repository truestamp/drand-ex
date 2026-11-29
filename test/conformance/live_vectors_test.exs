defmodule Drand.Conformance.LiveVectorsTest do
  # Rounds captured from the public mainnet and testnet relays, in both API
  # versions' shapes (see test/vectors/SOURCE.md).
  use ExUnit.Case, async: true

  alias Drand.{Beacon, ChainInfo, Chains, Verify}
  alias Drand.Test.Vectors

  @pinned %{
    "mainnet-default" => Chains.default(),
    "mainnet-quicknet" => Chains.quicknet(),
    "testnet-default" => Chains.testnet_default(),
    "testnet-quicknet-t" => Chains.testnet_quicknet()
  }

  for {name, doc} <- Vectors.live() do
    @name name
    @doc_ doc

    describe name do
      test "v1 and v2 chain info parse to the pinned chain" do
        assert {:ok, v2} = ChainInfo.from_map(@doc_["info"])
        assert {:ok, v1} = ChainInfo.from_map(@doc_["info_v1"])
        assert v2 == v1
        assert v2 == @pinned[@name]
        assert ChainInfo.to_map(v2) == @doc_["info"]
      end

      test "every round verifies, in both shapes, with the randomness v1 reports" do
        info = @pinned[@name]

        for raw <- @doc_["beacons"] do
          v2 = Map.delete(raw, "randomness")
          assert {:ok, from_v1} = Beacon.from_map(raw)
          assert {:ok, from_v2} = Beacon.from_map(v2)
          assert from_v1 == from_v2
          assert Base.encode16(from_v1.randomness, case: :lower) == raw["randomness"]
          assert Verify.verify(info, from_v1) == :ok, "round #{raw["round"]} failed"
          assert Beacon.to_map(from_v1) == raw
        end
      end

      test "the captured runs of consecutive rounds verify as a chain" do
        beacons = for raw <- @doc_["beacons"], do: elem(Beacon.from_map(raw), 1)
        assert Verify.verify_chain(@pinned[@name], beacons) == :ok
      end
    end
  end

  test "no round verifies against another chain" do
    for {name, doc} <- Vectors.live(), {other, info} <- @pinned, other != name do
      {:ok, beacon} = doc["beacons"] |> List.last() |> Beacon.from_map()
      assert {:error, _} = Verify.verify(info, beacon), "#{name} verified as #{other}"
    end
  end
end
