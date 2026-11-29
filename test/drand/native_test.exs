defmodule Drand.NativeTest do
  # Calls the NIF directly, so every error path is reached without Drand.Verify
  # rejecting the input first. native/drand_nif/src/tests.rs covers the same
  # ground from Rust; these tests check the atoms and argument handling at the
  # BEAM boundary.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Drand.{Beacon, Chains, Native, Scheme, Verify}
  alias Drand.Test.Vectors

  @g1_tag "BLS_SIG_BLS12381G1_XMD:SHA-256_SSWU_RO_NUL_"
  @g2_tag "BLS_SIG_BLS12381G2_XMD:SHA-256_SSWU_RO_NUL_"
  @reasons [:bad_group, :bad_public_key, :bad_signature, :verification_failed]

  # The BLS12-381 base field modulus.
  @p 0x1A0111EA397FE69A4B1BA7B6434BACD764774B84F38512BF6730D2A0F6B0F6241EABFFFEB153FFFFB9FEFFFFFFFFAAAB

  # Quicknet round 1's signature plus a G1 point of order 3, in two variants.
  # Each verifies if the signature group check is skipped, so these guard it.
  @g1_torsion [
    "acedaadb2e90078ab06cdef0e3f8baa9b4ad2a5dfa23f1cf3dc2102f8a33224e57ab9d158ab300a7601746263cf62e68",
    "b2318e878d5f62ac93e87c80c9d5235c7ab4de5fbf70a00ce7993b903e836daebbe5f27016c457eaa43bd25f8f77cf05"
  ]
  # A G2 point on the curve but outside the subgroup.
  @g2_torsion "af6ca6b6db9d38532bde1912a1cf4e0d3317c763f45fd5bca7e1840e57f1a6edac79b5ac24a0680fbb00a1b0c90ec8f6179e7c120db21b0808c5c4d196c3f17026ef3c5f90e28e97c6e9fc8bd441e6a39af1a9524188a0ebe6326b3c3359ebbf"

  # Round 1 of quicknet (G1 signature, G2 key) and of mainnet default (G2
  # signature, G1 key) in uncompressed form: the same points as the genuine
  # encodings, but SHA-256 of these signature bytes is not the round's
  # randomness, so they must never verify.
  @uncompressed %{
    g1: %{
      signature:
        "155e7cb2d5c613ee0b2e28d6750aabbb78c39dcc96bd9d38c2c2e12198df95571de8e8e402a0cc48871c7089a2b3af4b0fbb74ee8788264320f2501b0fa0dd56363bcec5ce4b113b2bf1de6e331116c79191af99234824f03aeb10ab1c4c7771",
      public_key:
        "03cf0f2896adee7eb8b5f01fcad3912212c437e0073e911fb90022d3e760183c8c4b450b6a0a6c3ac6a5776a2d1064510d1fec758c921cc22b0e17e63aaf4bcb5ed66304de9cf809bd274ca73bab4af5a6e9c76a4bc09e76eae8991ef5ece45a01a714f2edb74119a2f2b0d5a7c75ba902d163700a61bc224ededd8e63aef7be1aaf8e93d7a9718b047ccddb3eb5d68b0e5db2b6bfbb01c867749cadffca88b36c24f3012ba09fc4d3022c5c37dce0f977d3adb5d183c7477c442b1f04515273"
    },
    g2: %{
      signature:
        "0d61d9100567de44682506aea1a7a6fa6e5491cd27a0a0ed349ef6910ac5ac20ff7bc3e09d7c046566c9f7f3c6f3b10104990e7cb424998203d8f7de586fb7fa5f60045417a432684f85093b06ca91c769f0e7ca19268375e659c2a2352b46550c187bb0f3d48ee98ce592e7496be5a871065f694b2c188a63d032025581c4f99d85cbcb07f3e828603e40e22932eef40a44ac6d13c36098cb34a922a6b3249803ab4977e5611cc994c39904f5987bd8873055911bc6a94842bd537671ae2b43",
      public_key:
        "068f005eb8e6e4ca0a47c8a77ceaa5309a47978a7c71bc5cce96366b5d7a569937c529eeda66c7293784a9402801af31026fa5eef143aaa17c53b3c150d96a18051b718531af576803cfb9acf29b8774a8184e63c62da81ddf4d76fb0a65895c"
    }
  }

  # Everything Native.verify/5 takes for a live round, plus the beacon and
  # chain it came from.
  defp vector(file, index \\ 0) do
    doc = Vectors.live(file)
    {:ok, beacon} = doc["beacons"] |> Enum.at(index) |> Beacon.from_map()
    {:ok, scheme} = Scheme.fetch(doc["info"]["scheme"])
    {:ok, message} = Scheme.message(scheme, beacon.round, beacon.previous_signature)

    %{
      group: scheme.signature_group,
      dst: scheme.dst,
      public_key: Vectors.hex(doc["info"]["public_key"]),
      message: message,
      signature: beacon.signature,
      beacon: beacon
    }
  end

  defp g1, do: vector("mainnet-quicknet")
  defp g2, do: vector("mainnet-default")

  defp verify(v, overrides \\ []) do
    v = Map.merge(v, Map.new(overrides))
    Native.verify(v.group, v.dst, v.public_key, v.message, v.signature)
  end

  defp sizes(:g1), do: %{signature: 48, public_key: 96}
  defp sizes(:g2), do: %{signature: 96, public_key: 48}

  defp identity(size), do: <<0xC0, 0::size(size * 8 - 8)>>

  # A compressed encoding with x coordinate `x` (as x + 0i on G2).
  defp compressed_x(x, size) do
    <<top, rest::binary>> = <<x::size(size * 8)>>
    <<Bitwise.bor(top, 0x80), rest::binary>>
  end

  defp clear_compression_flag(<<top, rest::binary>>),
    do: <<Bitwise.band(top, 0x7F), rest::binary>>

  defp flip_sign(<<top, rest::binary>>), do: <<Bitwise.bxor(top, 0x20), rest::binary>>

  describe "genuine rounds" do
    test "verify on both groups" do
      assert verify(g1()) == :ok
      assert verify(g2()) == :ok
    end

    test "every live vector verifies" do
      for {file, doc} <- Vectors.live(), index <- 0..(length(doc["beacons"]) - 1) do
        assert verify(vector(file, index)) == :ok, "#{file} beacon #{index}"
      end
    end

    test "sub-binaries are read correctly" do
      v = g1()
      <<_, signature::binary>> = <<0>> <> v.signature
      assert verify(v, signature: signature) == :ok
    end
  end

  describe ":bad_group" do
    test "any atom other than :g1 or :g2" do
      for group <- [:g3, :G1, :ok, nil, true, :""] do
        assert verify(g1(), group: group) == {:error, :bad_group}
      end
    end
  end

  describe ":bad_public_key" do
    for group <- [:g1, :g2] do
      @group group

      test "#{group}: malformed, empty or wrong-length keys" do
        v = vector_for(@group)
        size = sizes(@group).public_key

        for key <- [
              "",
              <<1, 2, 3>>,
              binary_part(v.public_key, 0, size - 1),
              v.public_key <> <<0>>,
              :binary.copy(<<0xFF>>, size),
              :binary.copy(<<0xAA>>, 10_000_000)
            ] do
          assert verify(v, public_key: key) == {:error, :bad_public_key}
        end
      end

      test "#{group}: the identity" do
        v = vector_for(@group)

        assert verify(v, public_key: identity(sizes(@group).public_key)) ==
                 {:error, :bad_public_key}
      end

      test "#{group}: the uncompressed encoding of the genuine key" do
        v = vector_for(@group)
        key = Vectors.hex(@uncompressed[@group].public_key)
        assert byte_size(key) == 2 * sizes(@group).public_key
        assert verify(v, public_key: key) == {:error, :bad_public_key}

        assert verify(v, public_key: clear_compression_flag(v.public_key)) ==
                 {:error, :bad_public_key}
      end

      test "#{group}: an x coordinate at or above the field modulus" do
        v = vector_for(@group)

        for x <- [@p, @p + 1] do
          assert verify(v, public_key: compressed_x(x, sizes(@group).public_key)) ==
                   {:error, :bad_public_key}
        end
      end
    end

    test "a key from the other group" do
      assert verify(g1(), public_key: g2().public_key) == {:error, :bad_public_key}
      assert verify(g2(), public_key: g1().public_key) == {:error, :bad_public_key}
    end
  end

  describe ":bad_signature" do
    for group <- [:g1, :g2] do
      @group group

      test "#{group}: malformed, empty or wrong-length signatures" do
        v = vector_for(@group)
        size = sizes(@group).signature

        for sig <- [
              "",
              <<1, 2, 3>>,
              binary_part(v.signature, 0, size - 1),
              v.signature <> <<0>>,
              :binary.copy(<<0xFF>>, size),
              :binary.copy(<<0xAA>>, 10_000_000)
            ] do
          assert verify(v, signature: sig) == {:error, :bad_signature}
        end
      end

      test "#{group}: the identity, canonical or not" do
        v = vector_for(@group)
        size = sizes(@group).signature
        <<_, zeros::binary>> = identity(size)

        for sig <- [identity(size), <<0xE0, zeros::binary>>, <<0xC0, 0::size(size * 8 - 16), 1>>] do
          assert verify(v, signature: sig) == {:error, :bad_signature}
        end
      end

      test "#{group}: the uncompressed encoding of the genuine signature" do
        v = vector_for(@group)
        sig = Vectors.hex(@uncompressed[@group].signature)
        assert byte_size(sig) == 2 * sizes(@group).signature
        assert verify(v, signature: sig) == {:error, :bad_signature}

        assert verify(v, signature: clear_compression_flag(v.signature)) ==
                 {:error, :bad_signature}
      end

      test "#{group}: an x coordinate at or above the field modulus" do
        v = vector_for(@group)

        for x <- [@p, @p + 1] do
          assert verify(v, signature: compressed_x(x, sizes(@group).signature)) ==
                   {:error, :bad_signature}
        end
      end
    end

    test "a G1 signature outside the subgroup, never :ok or :verification_failed" do
      for hex <- @g1_torsion do
        assert verify(g1(), signature: Vectors.hex(hex)) == {:error, :bad_signature}
      end
    end

    test "a G2 signature outside the subgroup" do
      assert verify(g2(), signature: Vectors.hex(@g2_torsion)) == {:error, :bad_signature}
    end

    test "a signature from the other group" do
      assert verify(g1(), signature: g2().signature) == {:error, :bad_signature}
      assert verify(g2(), signature: g1().signature) == {:error, :bad_signature}
    end
  end

  describe ":verification_failed" do
    for group <- [:g1, :g2] do
      @group group

      test "#{group}: another message" do
        v = vector_for(@group)

        for message <- ["", <<0::256>>, :binary.copy("m", 10_000_000)] do
          assert verify(v, message: message) == {:error, :verification_failed}
        end
      end

      test "#{group}: another tag, including empty and very long ones" do
        v = vector_for(@group)

        for dst <- [@g1_tag, @g2_tag, "", :binary.copy("A", 10_000_000)], dst != v.dst do
          assert verify(v, dst: dst) == {:error, :verification_failed}
        end
      end

      test "#{group}: the negated signature or key" do
        v = vector_for(@group)
        assert verify(v, signature: flip_sign(v.signature)) == {:error, :verification_failed}
        assert verify(v, public_key: flip_sign(v.public_key)) == {:error, :verification_failed}
      end
    end
  end

  describe "arguments of the wrong type" do
    test "a non-atom group raises ArgumentError" do
      v = g1()

      for group <- ["g1", ~c"g1", 1, {:g1}] do
        assert_raise ArgumentError, fn -> verify(v, group: group) end
      end
    end

    test "a non-binary key, tag, message or signature raises ArgumentError" do
      v = g1()

      for field <- [:dst, :public_key, :message, :signature],
          value <- [nil, :g1, 1, 1.0, [], [v[field]], ~c"abc", <<1::3>>, %{}, {v[field]}, self()] do
        assert_raise ArgumentError, fn -> verify(v, [{field, value}]) end
      end
    end
  end

  describe "through Drand.Verify" do
    test "a beacon forged with a torsion point is refused" do
      %{beacon: beacon} = g1()

      for hex <- @g1_torsion do
        sig = Vectors.hex(hex)
        forged = %{beacon | signature: sig, randomness: Beacon.randomness(sig)}
        assert Verify.verify(Chains.quicknet(), forged) == {:error, :bad_signature}
      end
    end

    test "a beacon re-encoded uncompressed is refused" do
      for {group, chain} <- [g1: Chains.quicknet(), g2: Chains.default()] do
        %{beacon: beacon} = vector_for(group)
        sig = Vectors.hex(@uncompressed[group].signature)
        forged = %{beacon | signature: sig, randomness: Beacon.randomness(sig)}
        assert Verify.verify(chain, forged) == {:error, :bad_signature}
      end
    end

    test "chain info carrying an uncompressed key is refused" do
      for {group, chain} <- [g1: Chains.quicknet(), g2: Chains.default()] do
        %{beacon: beacon} = vector_for(group)
        info = %{chain | public_key: Vectors.hex(@uncompressed[group].public_key)}
        assert Verify.verify(info, beacon) == {:error, :bad_public_key}
      end
    end
  end

  test "concurrent callers each get their own answer" do
    cases =
      for v <- [g1(), g2()],
          {overrides, expected} <- [
            {[], :ok},
            {[signature: flip_sign(v.signature)], {:error, :verification_failed}},
            {[signature: "x"], {:error, :bad_signature}},
            {[public_key: "x"], {:error, :bad_public_key}}
          ],
          do: {v, overrides, expected}

    cases
    |> Stream.cycle()
    |> Enum.take(400)
    |> Task.async_stream(fn {v, overrides, expected} -> verify(v, overrides) == expected end,
      max_concurrency: 4 * System.schedulers_online()
    )
    |> Enum.each(fn result -> assert result == {:ok, true} end)
  end

  describe "properties" do
    property "arbitrary bytes as a key or signature never verify" do
      check all v <- member_of([g1(), g2()]),
                field <- member_of([:public_key, :signature]),
                bytes <- one_of([binary(), binary(length: 48), binary(length: 96)]),
                bytes != v[field],
                max_runs: 500 do
        assert {:error, reason} = verify(v, [{field, bytes}])
        assert reason in @reasons
      end
    end

    property "a compressed-looking signature that is not genuine is a bad signature" do
      # A random x coordinate is on the curve about half the time, but in the
      # subgroup with negligible probability, so the group check must catch
      # every such point before the pairing.
      check all v <- member_of([g1(), g2()]),
                <<top, rest::binary>> <- binary(length: sizes(v.group).signature),
                sig = <<Bitwise.bor(top, 0x80), rest::binary>>,
                sig != v.signature and sig != flip_sign(v.signature),
                max_runs: 500 do
        assert verify(v, signature: sig) == {:error, :bad_signature}
      end
    end

    property "any term in any position returns an error or raises ArgumentError" do
      check all v <- member_of([g1(), g2()]),
                field <- member_of([:group, :dst, :public_key, :message, :signature]),
                value <- one_of([term(), atom(:alphanumeric), binary()]),
                value != v[field],
                max_runs: 500 do
        try do
          assert {:error, reason} = verify(v, [{field, value}])
          assert reason in @reasons
        rescue
          ArgumentError -> :ok
        end
      end
    end
  end

  defp vector_for(:g1), do: g1()
  defp vector_for(:g2), do: g2()
end
