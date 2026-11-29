defmodule Drand.Test.Vectors do
  @moduledoc false
  # Loads the vendored vectors under test/vectors (see test/vectors/SOURCE.md).

  @root Path.expand("../vectors", __DIR__)

  @doc "Live chain captures as `{name, document}`."
  def live do
    for path <- Path.wildcard(Path.join(@root, "live/*.json")) |> Enum.sort() do
      {Path.basename(path, ".json"), read(path)}
    end
  end

  def live(name), do: read(Path.join(@root, "live/#{name}.json"))

  def go_schemes, do: read(Path.join(@root, "upstream/drand-go-schemes.json"))
  def js_client, do: read(Path.join(@root, "upstream/drand-client-js.json"))

  @doc "Chain info for a bare public key and scheme, as upstream tests build it."
  def bare_info(public_key_hex, scheme) do
    %Drand.ChainInfo{
      public_key: hex(public_key_hex),
      period: 1,
      genesis_time: 0,
      genesis_seed: "",
      chain_hash: <<0::256>>,
      scheme: scheme
    }
  end

  def hex(string), do: Base.decode16!(string, case: :mixed)

  defp read(path), do: path |> File.read!() |> JSON.decode!()
end
