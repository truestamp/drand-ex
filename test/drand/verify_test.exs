defmodule Drand.VerifyTest do
  use ExUnit.Case, async: true

  alias Drand.{Beacon, Chains, Verify}
  alias Drand.Test.Vectors

  setup_all do
    beacons =
      for raw <- Vectors.live("mainnet-default")["beacons"],
          do: elem(Beacon.from_map(raw), 1)

    quick = Vectors.live("mainnet-quicknet")["beacons"] |> hd() |> Beacon.from_map() |> elem(1)
    %{chained: Enum.take(beacons, 3), quick: quick}
  end

  test "a flipped bit in the signature fails", %{quick: b} do
    <<head::binary-size(10), byte, rest::binary>> = b.signature
    sig = <<head::binary, Bitwise.bxor(byte, 1), rest::binary>>

    assert {:error, _} =
             Verify.verify(Chains.quicknet(), %{
               b
               | signature: sig,
                 randomness: Beacon.randomness(sig)
             })
  end

  test "the right signature for the wrong round fails", %{quick: b} do
    assert Verify.verify(Chains.quicknet(), %{b | round: b.round + 1}) ==
             {:error, :verification_failed}
  end

  test "a beacon whose randomness was altered fails before the pairing check", %{quick: b} do
    assert Verify.verify(Chains.quicknet(), %{b | randomness: <<0::256>>}) ==
             {:error, :randomness_mismatch}
  end

  test "malformed keys and signatures are reported as such", %{quick: b} do
    assert Verify.verify(%{Chains.quicknet() | public_key: <<1, 2, 3>>}, b) ==
             {:error, :bad_public_key}

    sig = <<1, 2, 3>>

    assert Verify.verify(Chains.quicknet(), %{
             b
             | signature: sig,
               randomness: Beacon.randomness(sig)
           }) ==
             {:error, :bad_signature}
  end

  test "an unsupported scheme is refused", %{quick: b} do
    assert Verify.verify(%{Chains.quicknet() | scheme: "bls-bn254-unchained-on-g1"}, b) ==
             {:error, {:unsupported_scheme, "bls-bn254-unchained-on-g1"}}
  end

  describe "verify_chain/2" do
    test "accepts linked consecutive rounds", %{chained: beacons} do
      assert Verify.verify_chain(Chains.default(), beacons) == :ok
      assert Verify.verify_chain(Chains.default(), []) == :ok
    end

    test "finds a round whose link does not match the round before it", %{chained: [a, b, c]} do
      assert Verify.verify_chain(Chains.default(), [a, %{b | previous_signature: c.signature}, c]) ==
               {:error, {b.round, :broken_chain}}
    end

    test "requires ascending rounds", %{chained: [a, b, _]} do
      assert Verify.verify_chain(Chains.default(), [b, a]) == {:error, {a.round, :out_of_order}}
    end

    test "reports the first round that fails verification", %{chained: [a, b, c]} do
      assert Verify.verify_chain(Chains.default(), [a, b, %{c | round: c.round + 5}]) ==
               {:error, {c.round + 5, :verification_failed}}
    end
  end
end
