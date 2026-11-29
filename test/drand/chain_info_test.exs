defmodule Drand.ChainInfoTest do
  use ExUnit.Case, async: true

  alias Drand.{ChainInfo, Chains}

  @v2 ChainInfo.to_map(Chains.quicknet())

  test "from_map/1 rejects info whose declared hash does not match its fields" do
    tampered = Map.put(@v2, "period", 4)

    assert {:error, {:chain_hash_mismatch, expected: expected, computed: computed}} =
             ChainInfo.from_map(tampered)

    assert expected == Chains.quicknet().chain_hash
    refute computed == expected
  end

  test "a pinned hash cannot be paired with another public key" do
    swapped =
      Map.put(@v2, "public_key", ChainInfo.to_map(Chains.testnet_quicknet())["public_key"])

    assert {:error, {:chain_hash_mismatch, _}} = ChainInfo.from_map(swapped)
  end

  test "the beacon ID is hashed for any chain but default" do
    assert ChainInfo.hash(Chains.quicknet()) == Chains.quicknet().chain_hash

    refute ChainInfo.hash(%{Chains.quicknet() | beacon_id: "default"}) ==
             Chains.quicknet().chain_hash

    assert ChainInfo.hash(%{Chains.default() | beacon_id: ""}) == Chains.default().chain_hash
  end

  test "v1 info without schemeID or metadata takes the original defaults" do
    default = ChainInfo.to_map(Chains.default())

    v1 = %{
      "public_key" => default["public_key"],
      "period" => default["period"],
      "genesis_time" => default["genesis_time"],
      "groupHash" => default["genesis_seed"],
      "hash" => default["chain_hash"]
    }

    assert ChainInfo.from_map(v1) == {:ok, Chains.default()}
  end

  test "from_map/1 names the field it cannot read" do
    assert ChainInfo.from_map(%{@v2 | "public_key" => "zz"}) ==
             {:error, {:invalid_field, :public_key}}

    assert ChainInfo.from_map(%{@v2 | "period" => 0}) == {:error, {:invalid_field, :period}}

    assert ChainInfo.from_map(%{@v2 | "genesis_time" => "x"}) ==
             {:error, {:invalid_field, :genesis_time}}

    assert ChainInfo.from_map(Map.delete(@v2, "genesis_seed")) ==
             {:error, {:invalid_field, :genesis_seed}}

    assert ChainInfo.from_map(Map.delete(@v2, "chain_hash")) ==
             {:error, {:invalid_field, :chain_hash}}

    assert ChainInfo.from_map(%{@v2 | "scheme" => ""}) == {:error, {:invalid_field, :scheme}}
    assert ChainInfo.from_map(%{@v2 | "beacon_id" => 1}) == {:error, {:invalid_field, :beacon_id}}
    assert ChainInfo.from_map([]) == {:error, {:invalid_field, :chain_info}}
  end

  test "hex_hash/1 is the URL form of the chain hash" do
    assert ChainInfo.hex_hash(Chains.quicknet()) ==
             "52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971"
  end
end
