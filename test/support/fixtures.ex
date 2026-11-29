defmodule Drand.Test.Fixtures do
  @moduledoc false

  alias Drand.Test.Vectors

  defmodule StubTransport do
    @moduledoc false
    # A transport answering from a function in transport_opts, and reporting
    # each URL it was asked for to the test process.
    @behaviour Drand.Transport

    @impl true
    def get(url, opts) do
      if pid = opts[:notify], do: send(pid, {:requested, url})
      Keyword.fetch!(opts, :respond).(url)
    end
  end

  @doc "A quicknet client over StubTransport, answering by URL from `routes`."
  def stub_client(routes, opts \\ []) do
    respond = &route(routes, &1)

    Drand.Client.new!(
      Keyword.merge(
        [
          chain: Drand.Chains.quicknet(),
          relays: ["https://one.example", "https://two.example"],
          transport: StubTransport,
          transport_opts: [respond: respond, notify: self()]
        ],
        opts
      )
    )
  end

  defp route(routes, url) do
    Enum.find_value(routes, {:error, {:http_status, 404}}, fn {pattern, response} ->
      String.contains?(url, pattern) && response
    end)
  end

  @doc "A real quicknet round in v2 JSON shape."
  def quicknet_round(index \\ 0) do
    beacon = Enum.at(Vectors.live("mainnet-quicknet")["beacons"], index)
    Map.take(beacon, ["round", "signature"])
  end

  @doc "A real mainnet default round in v2 JSON shape, with its previous signature."
  def default_round(index \\ 0) do
    beacon = Enum.at(Vectors.live("mainnet-default")["beacons"], index)
    Map.take(beacon, ["round", "signature", "previous_signature"])
  end

  @doc """
  Round 1's signature in uncompressed form: the same point as the genuine
  encoding, but SHA-256 of these bytes is not the round's randomness.
  `:g1` is quicknet's, `:g2` mainnet default's.
  """
  def uncompressed_signature(:g1),
    do:
      Vectors.hex(
        "155e7cb2d5c613ee0b2e28d6750aabbb78c39dcc96bd9d38c2c2e12198df95571de8e8e402a0cc48" <>
          "871c7089a2b3af4b0fbb74ee8788264320f2501b0fa0dd56363bcec5ce4b113b2bf1de6e331116c7" <>
          "9191af99234824f03aeb10ab1c4c7771"
      )

  def uncompressed_signature(:g2),
    do:
      Vectors.hex(
        "0d61d9100567de44682506aea1a7a6fa6e5491cd27a0a0ed349ef6910ac5ac20ff7bc3e09d7c0465" <>
          "66c9f7f3c6f3b10104990e7cb424998203d8f7de586fb7fa5f60045417a432684f85093b06ca91c7" <>
          "69f0e7ca19268375e659c2a2352b46550c187bb0f3d48ee98ce592e7496be5a871065f694b2c188a" <>
          "63d032025581c4f99d85cbcb07f3e828603e40e22932eef40a44ac6d13c36098cb34a922a6b32498" <>
          "03ab4977e5611cc994c39904f5987bd8873055911bc6a94842bd537671ae2b43"
      )

  @doc "evmnet's real v1 chain info (BN254, an unsupported scheme), from drand-client."
  def evmnet_info_v1 do
    Vectors.js_client()["cases"]
    |> Enum.find_value(fn c ->
      c["info_v1"]["schemeID"] == "bls-bn254-unchained-on-g1" && c["info_v1"]
    end)
  end

  @doc """
  Quicknet's parameters under another beacon ID, with the chain hash
  recomputed: a valid chain that is not in `Drand.Chains`, so a client built
  from its hash has to fetch its info.
  """
  def unpinned_chain do
    info = %{Drand.Chains.quicknet() | beacon_id: "unpinned"}
    %{info | chain_hash: Drand.ChainInfo.hash(info)}
  end

  @doc "Chain info as v2 JSON, with `changes` applied over it."
  def info_map(info, changes \\ %{}), do: Map.merge(Drand.ChainInfo.to_map(info), changes)
end
