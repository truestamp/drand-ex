defmodule Drand.VerifyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Drand.{Beacon, Chains, Verify}
  alias Drand.Test.{Fixtures, Vectors}

  @beacons for raw <- Vectors.live("mainnet-default")["beacons"],
               do: elem(Beacon.from_map(raw), 1)

  @quick Vectors.live("mainnet-quicknet")["beacons"] |> hd() |> Beacon.from_map() |> elem(1)

  # Positions whose beacon directly follows the round before it, so the link
  # between them is checked. The vectors are runs of consecutive rounds.
  @linked for {%{round: r}, i} <- Enum.with_index(@beacons),
              i > 0,
              Enum.at(@beacons, i - 1).round == r - 1,
              do: i

  setup_all do
    %{chained: Enum.take(@beacons, 3), quick: @quick}
  end

  defp with_signature(beacon, sig),
    do: %{beacon | signature: sig, randomness: Beacon.randomness(sig)}

  test "a flipped bit in the signature fails", %{quick: b} do
    <<head::binary-size(10), byte, rest::binary>> = b.signature
    sig = <<head::binary, Bitwise.bxor(byte, 1), rest::binary>>
    assert {:error, _} = Verify.verify(Chains.quicknet(), with_signature(b, sig))
  end

  test "the right signature for the wrong round fails", %{quick: b} do
    assert Verify.verify(Chains.quicknet(), %{b | round: b.round + 1}) ==
             {:error, :verification_failed}
  end

  test "a beacon whose randomness was altered fails before the pairing check", %{quick: b} do
    assert Verify.verify(Chains.quicknet(), %{b | randomness: <<0::256>>}) ==
             {:error, :randomness_mismatch}

    assert Verify.verify(Chains.quicknet(), %{b | randomness: nil}) ==
             {:error, :randomness_mismatch}
  end

  test "malformed keys and signatures are reported as such", %{quick: b} do
    assert Verify.verify(%{Chains.quicknet() | public_key: <<1, 2, 3>>}, b) ==
             {:error, :bad_public_key}

    assert Verify.verify(Chains.quicknet(), with_signature(b, <<1, 2, 3>>)) ==
             {:error, :bad_signature}
  end

  # The documented order: a bad key is the reason even when the signature is
  # bad too. A caller can check a key alone by pairing it with any signature.
  test "a key that is not a point is reported before a bad signature", %{quick: b} do
    not_a_point = :binary.copy(<<0xFF>>, byte_size(Chains.quicknet().public_key))
    bad_sig = with_signature(b, :binary.copy(<<0xFF>>, byte_size(b.signature)))

    assert Verify.verify(%{Chains.quicknet() | public_key: not_a_point}, bad_sig) ==
             {:error, :bad_public_key}

    assert Verify.verify(Chains.quicknet(), bad_sig) == {:error, :bad_signature}
  end

  test "a key of the wrong size is refused before the pairing check", %{
    quick: q,
    chained: [a | _]
  } do
    for {chain, beacon} <- [{Chains.quicknet(), q}, {Chains.default(), a}],
        size <- [0, 47, 48, 49, 95, 97, 192] -- [byte_size(chain.public_key)] do
      key = :binary.copy(<<0xAA>>, size)
      assert Verify.verify(%{chain | public_key: key}, beacon) == {:error, :bad_public_key}
    end

    assert Verify.verify(%{Chains.quicknet() | public_key: nil}, q) == {:error, :bad_public_key}
  end

  test "a signature of the wrong size is refused before hashing", %{quick: q, chained: [a | _]} do
    for {chain, beacon} <- [{Chains.quicknet(), q}, {Chains.default(), a}],
        size <- [0, 47, 49, 95, 97, 192, 1_000_000] do
      sig = :binary.copy(<<0x80>>, size)
      assert Verify.verify(chain, with_signature(beacon, sig)) == {:error, :bad_signature}
    end

    # A G2-sized signature on a G1 scheme, and the other way round.
    assert Verify.verify(Chains.quicknet(), with_signature(q, a.signature)) ==
             {:error, :bad_signature}

    assert Verify.verify(Chains.default(), with_signature(a, q.signature)) ==
             {:error, :bad_signature}

    assert Verify.verify(Chains.quicknet(), %{q | signature: nil}) == {:error, :bad_signature}
  end

  test "an uncompressed signature, which hashes to other randomness, is refused" do
    for {group, chain} <- [g1: Chains.quicknet(), g2: Chains.default()] do
      beacon = round_one(chain)
      sig = Fixtures.uncompressed_signature(group)
      assert Verify.verify(chain, beacon) == :ok
      assert Verify.verify(chain, with_signature(beacon, sig)) == {:error, :bad_signature}
    end
  end

  test "a round past 2^64-1 cannot borrow an older round's signature", %{
    quick: q,
    chained: [a | _]
  } do
    for {chain, beacon} <- [{Chains.quicknet(), q}, {Chains.default(), a}], k <- [1, 2, 1000] do
      assert Verify.verify(chain, %{beacon | round: beacon.round + k * 2 ** 64}) ==
               {:error, :invalid_round}
    end

    assert Verify.verify(Chains.quicknet(), %{q | round: q.round - 2 ** 64}) ==
             {:error, :invalid_round}

    assert Verify.verify(Chains.quicknet(), %{q | round: 1.5}) == {:error, :invalid_round}
    assert Verify.verify(Chains.quicknet(), %{q | round: :x}) == {:error, :invalid_round}
  end

  test "round 1 of a chained chain links to the 32-byte genesis seed", %{chained: [a, b | _]} do
    assert a.round == 1
    assert a.previous_signature == Chains.default().genesis_seed
    assert Verify.verify(Chains.default(), a) == :ok

    assert Verify.verify(Chains.default(), %{b | previous_signature: a.previous_signature}) ==
             {:error, :bad_previous_signature}

    assert Verify.verify(Chains.default(), %{a | previous_signature: b.previous_signature}) ==
             {:error, :bad_previous_signature}

    assert Verify.verify(Chains.default(), %{b | previous_signature: 123}) ==
             {:error, :bad_previous_signature}

    assert Verify.verify(Chains.default(), %{b | previous_signature: nil}) ==
             {:error, :missing_previous_signature}

    assert Verify.verify(Chains.quicknet(), %{@quick | previous_signature: <<>>}) ==
             {:error, :unexpected_previous_signature}
  end

  test "an unsupported scheme is refused", %{quick: b} do
    assert Verify.verify(%{Chains.quicknet() | scheme: "bls-bn254-unchained-on-g1"}, b) ==
             {:error, {:unsupported_scheme, "bls-bn254-unchained-on-g1"}}

    assert Verify.verify(%{Chains.quicknet() | scheme: nil}, b) ==
             {:error, {:unsupported_scheme, nil}}
  end

  property "verify/2 never raises for any value in any field" do
    check all {chain, beacon} <-
                member_of([{Chains.quicknet(), @quick}, {Chains.default(), Enum.at(@beacons, 1)}]),
              target <- member_of([:beacon, :chain]),
              field <-
                if(target == :beacon,
                  do: member_of([:round, :signature, :randomness, :previous_signature]),
                  else: member_of([:public_key, :scheme])
                ),
              value <- one_of([term(), positive_integer(), binary(), bitstring(), constant(nil)]),
              max_runs: 500 do
      result =
        case target do
          :beacon -> Verify.verify(chain, Map.put(beacon, field, value))
          :chain -> Verify.verify(Map.put(chain, field, value), beacon)
        end

      assert result == :ok or match?({:error, _}, result)
    end
  end

  describe "verify_chain/2" do
    test "accepts linked consecutive rounds", %{chained: beacons} do
      assert Verify.verify_chain(Chains.default(), beacons) == :ok
      assert Verify.verify_chain(Chains.default(), []) == :ok
    end

    test "the vectors verify as a chain and include linked pairs" do
      assert Verify.verify_chain(Chains.default(), @beacons) == :ok
      assert length(@linked) >= 2
    end

    test "finds a round whose link does not match the round before it", %{chained: [a, b, c]} do
      assert Verify.verify_chain(Chains.default(), [a, %{b | previous_signature: c.signature}, c]) ==
               {:error, {b.round, :broken_chain}}
    end

    test "links after the first pair are checked against the round just before", %{
      chained: [a, b, c]
    } do
      assert Verify.verify_chain(Chains.default(), [a, b, %{c | previous_signature: a.signature}]) ==
               {:error, {c.round, :broken_chain}}
    end

    test "requires ascending rounds", %{chained: [a, b, _]} do
      assert Verify.verify_chain(Chains.default(), [b, a]) == {:error, {a.round, :out_of_order}}
    end

    test "a repeated round is out of order", %{chained: [a, b, _]} do
      assert Verify.verify_chain(Chains.default(), [a, a]) == {:error, {a.round, :out_of_order}}

      assert Verify.verify_chain(Chains.default(), [a, b, b]) ==
               {:error, {b.round, :out_of_order}}
    end

    test "reports the first round that fails verification", %{chained: [a, b, c]} do
      assert Verify.verify_chain(Chains.default(), [a, b, %{c | round: c.round + 5}]) ==
               {:error, {c.round + 5, :verification_failed}}
    end

    test "a wrapped round after a genuine one is refused, not skipped", %{chained: [a, b, _]} do
      wrapped = %{b | round: b.round + 2 ** 64}

      assert Verify.verify_chain(Chains.default(), [a, wrapped]) ==
               {:error, {wrapped.round, :invalid_round}}
    end

    property "any wrong link between consecutive rounds is a broken chain" do
      check all i <- member_of(@linked),
                link <- binary(length: 96),
                link != Enum.at(@beacons, i - 1).signature,
                max_runs: 200 do
        beacon = Enum.at(@beacons, i)
        tampered = List.replace_at(@beacons, i, %{beacon | previous_signature: link})

        assert Verify.verify_chain(Chains.default(), tampered) ==
                 {:error, {beacon.round, :broken_chain}}
      end
    end
  end

  defp round_one(chain) do
    name = if chain == Chains.quicknet(), do: "mainnet-quicknet", else: "mainnet-default"

    {:ok, beacon} =
      Vectors.live(name)["beacons"] |> Enum.find(&(&1["round"] == 1)) |> Beacon.from_map()

    beacon
  end
end
