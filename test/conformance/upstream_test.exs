defmodule Drand.Conformance.UpstreamTest do
  # Known-answer tests from drand's own Go and JavaScript test suites
  # (see test/vectors/SOURCE.md).
  use ExUnit.Case, async: true

  alias Drand.{Beacon, ChainInfo, Scheme, Verify}
  alias Drand.Test.Vectors

  describe "drand/drand crypto/schemes_test.go TestVerifyBeacon" do
    for v <- Vectors.go_schemes()["vectors"] do
      @v v
      test "#{v["scheme"]} round #{v["round"]}" do
        info = Vectors.bare_info(@v["public_key"], @v["scheme"])

        {:ok, beacon} =
          Beacon.from_map(Map.take(@v, ["round", "signature", "previous_signature"]))

        case Scheme.fetch(@v["scheme"]) do
          {:ok, _} ->
            assert Verify.verify(info, beacon) == :ok

          {:error, {:unsupported_scheme, "bls-bn254-unchained-on-g1"}} ->
            assert Verify.verify(info, beacon) ==
                     {:error, {:unsupported_scheme, "bls-bn254-unchained-on-g1"}}
        end
      end
    end

    test "covers every supported scheme except quicknet's, which the live vectors cover" do
      schemes = Vectors.go_schemes()["vectors"] |> Enum.map(& &1["scheme"]) |> MapSet.new()

      assert MapSet.subset?(
               MapSet.new(Scheme.supported() -- ["bls-unchained-g1-rfc9380"]),
               schemes
             )
    end
  end

  describe "drand/drand-client test/beacon-verification.test.ts verifyBeacon" do
    for c <- Vectors.js_client()["cases"] do
      @c c
      test "#{c["expect"]}: #{c["title"]}" do
        info = info(@c)

        result =
          with {:ok, beacon} <- Beacon.from_map(@c["beacon"]) do
            Verify.verify(info, beacon)
          end

        case {@c["expect"], info.scheme} do
          {"valid", "bls-bn254-unchained-on-g1"} ->
            assert result == {:error, {:unsupported_scheme, "bls-bn254-unchained-on-g1"}}

          {"valid", _} ->
            assert result == :ok

          {"invalid", _} ->
            assert {:error, _} = result
        end
      end
    end
  end

  # Cases with a full chain info carry a real chain hash, which must check out.
  defp info(%{"info_v1" => map}) do
    {:ok, info} = ChainInfo.from_map(map)
    info
  end

  defp info(%{"public_key" => key, "scheme" => scheme}), do: Vectors.bare_info(key, scheme)
end
