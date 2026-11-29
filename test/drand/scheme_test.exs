defmodule Drand.SchemeTest do
  use ExUnit.Case, async: true
  doctest Drand.Scheme

  alias Drand.Scheme

  test "supported/0 lists the four BLS12-381 schemes" do
    assert Scheme.supported() == [
             "bls-unchained-g1-rfc9380",
             "bls-unchained-on-g1",
             "pedersen-bls-chained",
             "pedersen-bls-unchained"
           ]
  end

  test "chained message prefixes the previous signature" do
    {:ok, scheme} = Scheme.fetch("pedersen-bls-chained")
    assert {:ok, digest} = Scheme.message(scheme, 7, "prev")
    assert digest == :crypto.hash(:sha256, "prev" <> <<7::unsigned-big-64>>)
  end

  test "a chained scheme needs a previous signature and an unchained one refuses it" do
    {:ok, chained} = Scheme.fetch("pedersen-bls-chained")
    {:ok, unchained} = Scheme.fetch("pedersen-bls-unchained")
    assert Scheme.message(chained, 1, nil) == {:error, :missing_previous_signature}
    assert Scheme.message(unchained, 1, "prev") == {:error, :unexpected_previous_signature}
  end
end
