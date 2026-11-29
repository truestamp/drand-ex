defmodule Drand.SchemeTest do
  use ExUnit.Case, async: true
  doctest Drand.Scheme

  alias Drand.Scheme

  @max_round 2 ** 64 - 1

  defp schemes, do: for(id <- Scheme.supported(), do: elem(Scheme.fetch(id), 1))

  test "supported/0 lists the four BLS12-381 schemes" do
    assert Scheme.supported() == [
             "bls-unchained-g1-rfc9380",
             "bls-unchained-on-g1",
             "pedersen-bls-chained",
             "pedersen-bls-unchained"
           ]
  end

  test "fetch/1 refuses any other scheme ID, or a term that is not one" do
    for id <- ["bls-bn254-unchained-on-g1", "", nil, :pedersen, 1] do
      assert Scheme.fetch(id) == {:error, {:unsupported_scheme, id}}
    end
  end

  test "signatures and keys are compressed points of the scheme's groups" do
    sizes =
      for s <- schemes(),
          into: %{},
          do: {s.id, {Scheme.signature_size(s), Scheme.public_key_size(s)}}

    assert sizes == %{
             "bls-unchained-g1-rfc9380" => {48, 96},
             "bls-unchained-on-g1" => {48, 96},
             "pedersen-bls-chained" => {96, 48},
             "pedersen-bls-unchained" => {96, 48}
           }
  end

  test "chained message prefixes the previous signature" do
    {:ok, scheme} = Scheme.fetch("pedersen-bls-chained")
    previous = :binary.copy(<<7>>, 96)
    assert {:ok, digest} = Scheme.message(scheme, 7, previous)
    assert digest == :crypto.hash(:sha256, previous <> <<7::unsigned-big-64>>)
  end

  test "a chained scheme needs a previous signature and an unchained one refuses it" do
    {:ok, chained} = Scheme.fetch("pedersen-bls-chained")
    {:ok, unchained} = Scheme.fetch("pedersen-bls-unchained")
    assert Scheme.message(chained, 1, nil) == {:error, :missing_previous_signature}
    assert Scheme.message(unchained, 1, "prev") == {:error, :unexpected_previous_signature}
    assert Scheme.message(unchained, 1, "") == {:error, :unexpected_previous_signature}
  end

  test "a chained previous signature is a signature, or the 32-byte genesis seed on round 1" do
    {:ok, chained} = Scheme.fetch("pedersen-bls-chained")
    seed = :binary.copy(<<1>>, 32)
    signature = :binary.copy(<<2>>, 96)

    assert {:ok, _} = Scheme.message(chained, 1, seed)
    assert {:ok, _} = Scheme.message(chained, 2, signature)
    assert {:ok, _} = Scheme.message(chained, @max_round, signature)

    for {round, previous} <- [
          {1, signature},
          {1, <<>>},
          {1, :binary.copy(<<1>>, 31)},
          {2, seed},
          {2, :binary.copy(<<2>>, 95)},
          {2, :binary.copy(<<2>>, 97)},
          {2, :binary.copy(<<2>>, 192)},
          {2, 123},
          {2, <<1::3>>}
        ] do
      assert Scheme.message(chained, round, previous) == {:error, :bad_previous_signature},
             "round #{round}, #{inspect(previous)}"
    end
  end

  test "only rounds in 1..2^64-1 have a message, on every scheme" do
    for scheme <- schemes() do
      previous = if scheme.chained, do: :binary.copy(<<2>>, 96)

      assert {:ok, _} = Scheme.message(scheme, @max_round, previous)

      for round <- [0, -1, @max_round + 1, 2 ** 64 + 2, -(2 ** 64) + 2, 1.5, "1", nil, :x] do
        assert Scheme.message(scheme, round, previous) == {:error, :invalid_round},
               "#{scheme.id} round #{inspect(round)}"
      end
    end
  end
end
