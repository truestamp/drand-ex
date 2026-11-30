Code.require_file("../../test/support/vectors.ex", __DIR__)
Code.require_file("local_relay.exs", __DIR__)

defmodule Drand.Bench.Data do
  @moduledoc false
  # Inputs shared by the benchmarks and the burn-in: the genuine rounds in
  # test/vectors and the sweep captures a local relay serves.

  alias Drand.{Beacon, Chains, ChainInfo, Client}
  alias Drand.Test.Vectors

  @doc "One genuine `{info, beacon}` per scheme, keyed by scheme ID."
  def genuine_by_scheme do
    Vectors.genuine()
    |> Enum.uniq_by(fn {_, info, _} -> info.scheme end)
    |> Map.new(fn {_, info, beacon} -> {info.scheme, {info, beacon}} end)
  end

  @doc "Every genuine `{info, beacon}` in test/vectors."
  def genuine, do: for({_, info, beacon} <- Vectors.genuine(), do: {info, beacon})

  @doc "The sweep's rounds on supported chains, as `{chain, [beacon]}`."
  def sweep_rounds do
    for {name, doc} <- Vectors.sweep(), chain = Vectors.pinned(name), chain != nil do
      {chain, for(raw <- doc["rounds"], do: raw["v2"] |> Beacon.from_map() |> elem(1))}
    end
  end

  @doc "What a local relay serves: `{chain_hash_hex, round}` to the v2 JSON."
  def relay_rounds do
    for {chain, beacons} <- sweep_rounds(), beacon <- beacons, into: %{} do
      map = Beacon.to_map(beacon) |> Map.delete("randomness")
      {{ChainInfo.hex_hash(chain), beacon.round}, map}
    end
  end

  @doc "A v2 relay body for one round, as a relay sends it."
  def relay_body(beacon), do: beacon |> Beacon.to_map() |> Map.delete("randomness")

  @doc "A client for `chain` reading from `urls` in order."
  def client(chain, urls, transport_opts \\ []) do
    Client.new!(chain: chain, relays: urls, transport_opts: transport_opts)
  end

  def quicknet, do: Chains.quicknet()
  def default, do: Chains.default()

  @doc "Wall-clock statistics for a list of microsecond timings."
  def percentiles([]), do: %{n: 0}

  def percentiles(times) do
    sorted = Enum.sort(times)
    n = length(sorted)
    at = fn q -> Enum.at(sorted, min(n - 1, trunc(q * n))) end
    %{n: n, p50: at.(0.5), p90: at.(0.9), p99: at.(0.99), max: List.last(sorted)}
  end
end
