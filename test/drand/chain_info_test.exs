defmodule Drand.ChainInfoTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Drand.{ChainInfo, Chains, Scheme}
  import Drand.Test.Fixtures, only: [evmnet_info_v1: 0, info_map: 2]

  @v2 ChainInfo.to_map(Chains.quicknet())
  @max_period 2 ** 32 - 1
  @min_genesis -(2 ** 63)
  @max_genesis 2 ** 63 - 1

  # Chain info with `changes` applied and its chain hash recomputed, so only
  # the field checks can refuse it.
  defp rehashed(info, changes) do
    info = struct!(info, changes)
    %{info | chain_hash: ChainInfo.hash(info)}
  end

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

  test "upper-case hex parses to the same chain" do
    upper =
      Map.new(@v2, fn
        {key, value} when key in ["public_key", "genesis_seed", "chain_hash"] ->
          {key, String.upcase(value)}

        pair ->
          pair
      end)

    assert ChainInfo.from_map(upper) == {:ok, Chains.quicknet()}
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

  test "an empty beacon ID is refused, even where it would hash like \"default\"" do
    # The hash omits both "" and "default", so only the field check refuses it.
    assert ChainInfo.hash(%{Chains.default() | beacon_id: ""}) == Chains.default().chain_hash

    assert ChainInfo.from_map(info_map(Chains.default(), %{"beacon_id" => ""})) ==
             {:error, {:invalid_field, :beacon_id}}

    v1 =
      Chains.default()
      |> info_map(%{"metadata" => %{"beaconID" => ""}})
      |> Map.delete("beacon_id")

    assert ChainInfo.from_map(v1) == {:error, {:invalid_field, :beacon_id}}
  end

  describe "fields must fit the chain hash" do
    test "timing that would alias the genuine chain's under a pinned hash is refused" do
      # The hash keeps period's low 32 bits and genesis_time's low 64, so each
      # of these used to match the genuine chain hash.
      quicknet = Chains.quicknet()

      for {changes, field} <- [
            {%{"period" => quicknet.period + 2 ** 32}, :period},
            {%{"period" => quicknet.period + 1000 * 2 ** 32}, :period},
            {%{"genesis_time" => quicknet.genesis_time + 2 ** 64}, :genesis_time},
            {%{"genesis_time" => quicknet.genesis_time - 2 ** 64}, :genesis_time}
          ] do
        assert ChainInfo.from_map(info_map(quicknet, changes)) ==
                 {:error, {:invalid_field, field}}
      end
    end

    test "period is in 1..2^32-1 and genesis_time a signed 64-bit integer" do
      quicknet = Chains.quicknet()

      for {field, value} <- [
            period: 1,
            period: @max_period,
            genesis_time: @min_genesis,
            genesis_time: 0,
            genesis_time: @max_genesis
          ] do
        info = rehashed(quicknet, [{field, value}])
        assert ChainInfo.check_hash(info) == {:ok, info}
        assert ChainInfo.from_map(ChainInfo.to_map(info)) == {:ok, info}
      end

      for {field, value} <- [
            period: 0,
            period: @max_period + 1,
            period: 1.5,
            genesis_time: @min_genesis - 1,
            genesis_time: @max_genesis + 1,
            genesis_time: nil
          ] do
        info = %{quicknet | field => value}
        assert ChainInfo.check_hash(info) == {:error, {:invalid_field, field}}
        assert_raise ArgumentError, ~r/cannot hash chain info/, fn -> ChainInfo.hash(info) end
      end
    end

    test "the genesis seed and the chain hash are 32 bytes" do
      quicknet = Chains.quicknet()
      seed = quicknet.genesis_seed

      # Moving the seed's last byte into the beacon ID keeps the preimage, and
      # so the hash, the same.
      <<short_seed::binary-size(31), last>> = seed
      moved = %{quicknet | genesis_seed: short_seed, beacon_id: <<last>> <> quicknet.beacon_id}
      assert ChainInfo.hash(moved) == quicknet.chain_hash
      assert ChainInfo.check_hash(moved) == {:error, {:invalid_field, :genesis_seed}}

      assert ChainInfo.check_hash(%{quicknet | genesis_seed: seed <> <<0>>}) ==
               {:error, {:invalid_field, :genesis_seed}}

      assert ChainInfo.check_hash(%{quicknet | genesis_seed: nil}) ==
               {:error, {:invalid_field, :genesis_seed}}

      assert ChainInfo.from_map(info_map(quicknet, %{"chain_hash" => "abcd"})) ==
               {:error, {:invalid_field, :chain_hash}}
    end

    test "the public key is the size the scheme's key group takes" do
      quicknet = Chains.quicknet()
      default = Chains.default()

      # Moving the seed's first byte onto the end of the key keeps the hash.
      <<first, rest::binary>> = quicknet.genesis_seed
      moved = %{quicknet | public_key: quicknet.public_key <> <<first>>, genesis_seed: rest}
      assert ChainInfo.hash(moved) == quicknet.chain_hash
      assert ChainInfo.check_hash(moved) == {:error, {:invalid_field, :public_key}}

      for {info, scheme} <- [
            {quicknet, "pedersen-bls-chained"},
            {quicknet, "pedersen-bls-unchained"},
            {default, "bls-unchained-g1-rfc9380"},
            {default, "bls-unchained-on-g1"}
          ] do
        assert ChainInfo.from_map(info_map(info, %{"scheme" => scheme})) ==
                 {:error, {:invalid_field, :public_key}}
      end

      # Quicknet's key with the scheme left out: the default scheme is chained,
      # whose keys are 48 bytes.
      assert ChainInfo.from_map(Map.delete(@v2, "scheme")) ==
               {:error, {:invalid_field, :public_key}}

      assert ChainInfo.check_hash(%{quicknet | public_key: nil}) ==
               {:error, {:invalid_field, :public_key}}
    end

    test "info naming an unsupported scheme still parses, whatever its key size" do
      assert {:ok, %ChainInfo{scheme: "bls-bn254-unchained-on-g1", beacon_id: "evmnet"} = evmnet} =
               ChainInfo.from_map(evmnet_info_v1())

      assert byte_size(evmnet.public_key) == 128

      assert {:ok, _} =
               ChainInfo.from_map(
                 info_map(Chains.default(), %{"scheme" => "bls-bn254-unchained-on-g1"})
               )
    end

    test "a hand-built struct with a bad scheme or beacon ID is refused" do
      quicknet = Chains.quicknet()

      assert ChainInfo.check_hash(%{quicknet | scheme: nil}) ==
               {:error, {:invalid_field, :scheme}}

      assert ChainInfo.check_hash(%{quicknet | scheme: ""}) == {:error, {:invalid_field, :scheme}}

      assert ChainInfo.check_hash(%{quicknet | beacon_id: nil}) ==
               {:error, {:invalid_field, :beacon_id}}
    end
  end

  test "hex_hash/1 is the URL form of the chain hash" do
    assert ChainInfo.hex_hash(Chains.quicknet()) ==
             "52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971"
  end

  describe "properties" do
    defp info_gen do
      gen all scheme <- member_of(Scheme.supported()),
              period <- one_of([integer(1..60), integer(1..@max_period)]),
              genesis <- one_of([integer(0..2_000_000_000), integer(@min_genesis..@max_genesis)]),
              seed <- binary(length: 32),
              beacon_id <-
                one_of([
                  constant("default"),
                  string(:alphanumeric, min_length: 1, max_length: 16)
                ]) do
        {:ok, s} = Scheme.fetch(scheme)
        key = :binary.copy(<<0xA5>>, Scheme.public_key_size(s))

        info = %ChainInfo{
          public_key: key,
          period: period,
          genesis_time: genesis,
          genesis_seed: seed,
          chain_hash: <<0::256>>,
          scheme: scheme,
          beacon_id: beacon_id
        }

        %{info | chain_hash: ChainInfo.hash(info)}
      end
    end

    property "info with every field in range round-trips, and the hash preimage keeps its timing" do
      check all info <- info_gen() do
        assert ChainInfo.from_map(ChainInfo.to_map(info)) == {:ok, info}

        preimage =
          <<info.period::unsigned-big-32, info.genesis_time::signed-big-64>> <>
            info.public_key <> info.genesis_seed

        <<period::unsigned-big-32, genesis::signed-big-64, _::binary>> = preimage
        assert {period, genesis} == {info.period, info.genesis_time}
      end
    end

    property "timing outside the hash's range is refused, never truncated" do
      check all info <- info_gen(),
                field <- member_of(["period", "genesis_time"]),
                k <- one_of([integer(1..1000), integer(-1000..-1)]),
                max_runs: 200 do
        map = ChainInfo.to_map(info)
        width = if field == "period", do: 2 ** 32, else: 2 ** 64
        changed = Map.put(map, field, map[field] + k * width)

        assert ChainInfo.from_map(changed) ==
                 {:error, {:invalid_field, String.to_existing_atom(field)}}
      end
    end

    property "moving bytes across the key and seed boundary is refused" do
      check all info <- info_gen(),
                k <- integer(1..31),
                direction <- member_of([:to_key, :to_seed]) do
        {key, seed} =
          case direction do
            :to_key ->
              <<moved::binary-size(^k), rest::binary>> = info.genesis_seed
              {info.public_key <> moved, rest}

            :to_seed ->
              size = byte_size(info.public_key) - k
              <<rest::binary-size(^size), moved::binary>> = info.public_key
              {rest, moved <> info.genesis_seed}
          end

        moved = %{info | public_key: key, genesis_seed: seed}
        assert ChainInfo.hash(moved) == info.chain_hash
        assert {:error, {:invalid_field, field}} = ChainInfo.check_hash(moved)
        assert field in [:public_key, :genesis_seed]
      end
    end
  end
end
