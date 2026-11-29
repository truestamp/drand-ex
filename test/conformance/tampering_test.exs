defmodule Drand.Conformance.TamperingTest do
  # Every genuine round in test/vectors verifies, and no change to it does:
  # not one bit of its signature, its previous signature, its round or its
  # chain's public key. Signatures and keys verify only in their canonical
  # compressed encoding, checked against a decoder independent of blst
  # (Drand.Test.Curve).
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Drand.{Beacon, Native, Scheme, Verify}
  alias Drand.Test.{Curve, Vectors}

  @genuine Vectors.genuine()
  @per_key Vectors.genuine_per_key()

  # The bits of a compressed point's first byte: compression, infinity, sign.
  @compression_bit 0
  @infinity_bit 1
  @sign_bit 2

  defp flip(bytes, bit) do
    <<pre::bitstring-size(^bit), b::1, post::bitstring>> = bytes
    <<pre::bitstring, 1 - b::1, post::bitstring>>
  end

  defp with_signature(beacon, signature),
    do: %{beacon | signature: signature, randomness: Beacon.randomness(signature)}

  # Runs `fun` over `items` on every scheduler, and returns the results.
  defp parallel(items, fun) do
    items
    |> Task.async_stream(fun, ordered: true, timeout: :infinity)
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp native(info, beacon, overrides) do
    {:ok, scheme} = Scheme.fetch(info.scheme)
    {:ok, message} = Scheme.message(scheme, beacon.round, beacon.previous_signature)
    key = Keyword.get(overrides, :public_key, info.public_key)
    signature = Keyword.get(overrides, :signature, beacon.signature)
    Native.verify(scheme.signature_group, scheme.dst, key, message, signature)
  end

  test "the vectors cover every supported scheme and both signature groups" do
    schemes = @genuine |> Enum.map(fn {_, info, _} -> info.scheme end) |> MapSet.new()
    assert schemes == MapSet.new(Scheme.supported())
    assert length(@genuine) >= 100
    assert length(@per_key) >= 8

    for {label, info, beacon} <- @genuine do
      assert Verify.verify(info, beacon) == :ok, label
    end
  end

  test "every single-bit change to every genuine signature is refused" do
    results =
      parallel(@genuine, fn {label, info, beacon} ->
        for bit <- 0..(bit_size(beacon.signature) - 1) do
          {label, bit, Verify.verify(info, with_signature(beacon, flip(beacon.signature, bit)))}
        end
      end)

    for {label, bit, result} <- List.flatten(results) do
      assert result in [{:error, :bad_signature}, {:error, :verification_failed}],
             "#{label} bit #{bit}: #{inspect(result)}"

      # A cleared compression flag or a set infinity flag is never a
      # compressed point; a flipped sign is the negated point, which decodes
      # but does not verify.
      case bit do
        b when b in [@compression_bit, @infinity_bit] -> assert result == {:error, :bad_signature}
        @sign_bit -> assert result == {:error, :verification_failed}, label
        _ -> :ok
      end
    end
  end

  test "every single-bit change to a previous signature, a round or a public key is refused" do
    cases =
      for {label, info, beacon} <- @per_key,
          {field, bits} <- [
            previous_signature: bit_size(beacon.previous_signature || <<>>),
            round: 64,
            public_key: bit_size(info.public_key)
          ],
          bit <- 0..(bits - 1)//1,
          do: {label, info, beacon, field, bit}

    assert Enum.any?(cases, &match?({_, _, _, :previous_signature, _}, &1))

    results =
      parallel(cases, fn {label, info, beacon, field, bit} ->
        result =
          case field do
            :previous_signature ->
              Verify.verify(info, %{
                beacon
                | previous_signature: flip(beacon.previous_signature, bit)
              })

            :round ->
              <<round::64>> = flip(<<beacon.round::64>>, bit)
              Verify.verify(info, %{beacon | round: round})

            :public_key ->
              Verify.verify(%{info | public_key: flip(info.public_key, bit)}, beacon)
          end

        {label, field, bit, result}
      end)

    for {label, field, bit, result} <- results do
      assert {:error, _} = result, "#{label} #{field} bit #{bit} verified"
    end
  end

  property "any byte replaced in any field of any genuine round is refused" do
    check all {label, info, beacon} <- member_of(@genuine),
              field <-
                member_of(
                  [:signature, :public_key, :round] ++
                    if(beacon.previous_signature, do: [:previous_signature], else: [])
                ),
              bytes =
                (case field do
                   :public_key -> info.public_key
                   :round -> <<beacon.round::64>>
                   other -> Map.fetch!(beacon, other)
                 end),
              index <- integer(0..(byte_size(bytes) - 1)),
              byte <- integer(0..255),
              byte != :binary.at(bytes, index),
              max_runs: 500 do
      tampered =
        binary_part(bytes, 0, index) <>
          <<byte>> <> binary_part(bytes, index + 1, byte_size(bytes) - index - 1)

      result =
        case field do
          :signature -> Verify.verify(info, with_signature(beacon, tampered))
          :public_key -> Verify.verify(%{info | public_key: tampered}, beacon)
          :round -> Verify.verify(info, %{beacon | round: :binary.decode_unsigned(tampered)})
          :previous_signature -> Verify.verify(info, %{beacon | previous_signature: tampered})
        end

      assert {:error, _} = result, "#{label}: #{field} byte #{index} set to #{byte} verified"
    end
  end

  property "no other byte string verifies in place of a genuine signature" do
    check all {label, info, beacon} <- member_of(@genuine),
              signature <-
                one_of([
                  # A few bits flipped anywhere.
                  map(
                    list_of(integer(0..(bit_size(beacon.signature) - 1)),
                      min_length: 1,
                      max_length: 4
                    ),
                    fn bits ->
                      Enum.reduce(bits, beacon.signature, &flip(&2, &1))
                    end
                  ),
                  # Truncated, extended, or replaced outright.
                  map(
                    integer(0..(byte_size(beacon.signature) - 1)),
                    &binary_part(beacon.signature, 0, &1)
                  ),
                  map(binary(min_length: 1, max_length: 8), &(beacon.signature <> &1)),
                  binary(length: byte_size(beacon.signature))
                ]),
              max_runs: 500 do
      if signature != beacon.signature do
        refute native(info, beacon, signature: signature) == :ok, label
        refute Verify.verify(info, with_signature(beacon, signature)) == :ok, label
      end
    end
  end

  describe "the canonical encoding" do
    test "every genuine signature and key decodes to a point on its curve and re-encodes to itself" do
      points =
        Enum.map(@genuine, fn {_, _, beacon} -> beacon.signature end) ++
          Enum.map(@per_key, fn {_, info, _} -> info.public_key end)

      for bytes <- Enum.uniq(points) do
        assert {:ok, point} = Curve.decode(bytes)
        assert Curve.on_curve?(point)
        assert Curve.compress(point) == bytes
      end
    end

    test "every other encoding of a genuine signature is refused" do
      results =
        parallel(@genuine, fn {label, info, beacon} ->
          for {kind, other} <- Curve.non_canonical(beacon.signature) do
            {label, kind, native(info, beacon, signature: other),
             Verify.verify(info, with_signature(beacon, other))}
          end
        end)

      results = List.flatten(results)
      kinds = results |> Enum.map(&elem(&1, 1)) |> MapSet.new()
      assert MapSet.subset?(MapSet.new([:uncompressed, :uncompressed_flagged, :x0_plus_p]), kinds)

      for {label, kind, from_native, from_verify} <- results do
        assert from_native == {:error, :bad_signature},
               "#{label} #{kind}: #{inspect(from_native)}"

        assert from_verify == {:error, :bad_signature},
               "#{label} #{kind}: #{inspect(from_verify)}"
      end
    end

    test "every other encoding of a genuine public key is refused" do
      for {label, info, beacon} <- @per_key,
          {kind, other} <- Curve.non_canonical(info.public_key) do
        assert native(info, beacon, public_key: other) == {:error, :bad_public_key},
               "#{label} #{kind}"

        assert Verify.verify(%{info | public_key: other}, beacon) == {:error, :bad_public_key}
      end
    end
  end
end
