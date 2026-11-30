defmodule Drand.Test.Vectors do
  @moduledoc false
  # Loads the vendored vectors under test/vectors (see test/vectors/SOURCE.md).

  alias Drand.{Beacon, ChainInfo, Chains, Scheme}

  @root Path.expand("../vectors", __DIR__)

  @doc "Live chain captures as `{name, document}`."
  def live do
    for path <- Path.wildcard(Path.join(@root, "live/*.json")) |> Enum.sort() do
      {Path.basename(path, ".json"), read(path)}
    end
  end

  def live(name), do: read(Path.join(@root, "live/#{name}.json"))

  @doc "The relay sweep's captures (every chain, both API shapes) as `{name, document}`."
  def sweep do
    for path <- Path.wildcard(Path.join(@root, "sweep/*net-*.json")) |> Enum.sort() do
      {Path.basename(path, ".json"), read(path)}
    end
  end

  def sweep(name), do: read(Path.join(@root, "sweep/#{name}.json"))

  @doc "Raw relay responses to edge-case requests, from the relay sweep."
  def edge_responses, do: read(Path.join(@root, "sweep/edge-responses.json"))["cases"]

  def go_schemes, do: read(Path.join(@root, "upstream/drand-go-schemes.json"))
  def js_client, do: read(Path.join(@root, "upstream/drand-client-js.json"))

  @doc "The pinned chain a capture's name refers to, or nil for an unsupported one."
  def pinned("mainnet-quicknet"), do: Chains.quicknet()
  def pinned("mainnet-default"), do: Chains.default()
  def pinned("testnet-quicknet-t"), do: Chains.testnet_quicknet()
  def pinned("testnet-default"), do: Chains.testnet_default()
  def pinned(_name), do: nil

  @doc """
  Every round in test/vectors that verifies, as `{label, chain_info, beacon}`:
  the live and sweep captures, and the valid upstream vectors on a supported
  scheme. Upstream vectors built from a bare public key get bare chain info.
  """
  def genuine do
    live =
      for {name, doc} <- live(), raw <- doc["beacons"] do
        {"live #{name} #{raw["round"]}", pinned(name), beacon!(raw)}
      end

    sweep =
      for {name, doc} <- sweep(), info <- [pinned(name)], info != nil, raw <- doc["rounds"] do
        {"sweep #{name} #{raw["round"]}", info, beacon!(raw["v1"])}
      end

    go =
      for v <- go_schemes()["vectors"], supported?(v["scheme"]) do
        raw = Map.take(v, ["round", "signature", "previous_signature"])
        {"go #{v["scheme"]} #{v["round"]}", bare_info(v["public_key"], v["scheme"]), beacon!(raw)}
      end

    js =
      for c <- js_client()["cases"],
          c["expect"] == "valid",
          info <- [js_info(c)],
          supported?(info.scheme) do
        {"js #{c["title"]}", info, beacon!(c["beacon"])}
      end

    live ++ sweep ++ go ++ js
  end

  @doc "One genuine round per distinct public key, the first in `genuine/0` order."
  def genuine_per_key, do: Enum.uniq_by(genuine(), fn {_, info, _} -> info.public_key end)

  @doc "Chain info for a bare public key and scheme, as upstream tests build it."
  def bare_info(public_key_hex, scheme) do
    %ChainInfo{
      public_key: hex(public_key_hex),
      period: 1,
      genesis_time: 0,
      genesis_seed: "",
      chain_hash: <<0::256>>,
      scheme: scheme
    }
  end

  def hex(string), do: Base.decode16!(string, case: :mixed)

  @doc "`bytes` with bit `bit` (0 is the most significant bit of the first byte) flipped."
  def flip_bit(bytes, bit) do
    <<pre::bitstring-size(^bit), b::1, post::bitstring>> = bytes
    <<pre::bitstring, 1 - b::1, post::bitstring>>
  end

  defp js_info(%{"info_v1" => map}) do
    {:ok, info} = ChainInfo.from_map(map)
    info
  end

  defp js_info(%{"public_key" => key, "scheme" => scheme}), do: bare_info(key, scheme)

  defp supported?(scheme), do: match?({:ok, _}, Scheme.fetch(scheme))

  defp beacon!(raw) do
    {:ok, beacon} = Beacon.from_map(raw)
    beacon
  end

  defp read(path), do: path |> File.read!() |> JSON.decode!()
end
