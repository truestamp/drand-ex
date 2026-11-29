# Tests against the public drand relays. Excluded by default; run them with
# `mix test.live`. They need network access and make a few hundred small
# requests, spread over every relay in Drand.Chains.
#
# Every relay in Drand.Chains is expected to be up, and a failure is a
# failure. If one is known to be down, list its URL in DRAND_LIVE_SKIP
# (comma-separated) to have its tests reported as skipped:
#
#     DRAND_LIVE_SKIP=https://api3.drand.sh mix test.live

defmodule Drand.LiveTest.Helpers do
  @moduledoc false

  alias Drand.{Beacon, Chains, Relay}
  alias Drand.Test.Vectors

  @skip System.get_env("DRAND_LIVE_SKIP", "") |> String.split(",", trim: true)

  def skipped?(%Relay{url: url}), do: url in @skip
  def skip_reason(relay), do: "#{relay.url} is listed in DRAND_LIVE_SKIP"

  @doc "The relays of a network as {relay, api} pairs: drand.sh over v2 and v1, others over v1."
  def relay_apis(relays) do
    for relay <- relays, api <- if(relay.api == :v2, do: [:v2, :v1], else: [:v1]) do
      %{relay | api: api}
    end
  end

  def mainnet do
    [
      {"mainnet-quicknet", Chains.quicknet(), relay_apis(Chains.mainnet_relays())},
      {"mainnet-default", Chains.default(), relay_apis(Chains.mainnet_relays())}
    ]
  end

  def testnet do
    [
      {"testnet-quicknet-t", Chains.testnet_quicknet(), relay_apis(Chains.testnet_relays())},
      {"testnet-default", Chains.testnet_default(), relay_apis(Chains.testnet_relays())}
    ]
  end

  @doc "The sweep's captured rounds of a chain, by round number."
  def captured(name) do
    Map.new(Vectors.sweep(name)["rounds"], fn raw ->
      {:ok, beacon} = Beacon.from_map(raw["v1"])
      {raw["round"], beacon}
    end)
  end

  @doc "A historic round from the sweep that is not an early round or part of the run."
  def historic(name) do
    doc = Vectors.sweep(name)
    start = doc["consecutive_run_start"]

    doc["rounds"]
    |> Enum.map(& &1["round"])
    |> Enum.find(&(&1 > 1_000_000 and &1 not in start..(start + 9)))
  end

  def run_start(name), do: Vectors.sweep(name)["consecutive_run_start"]

  def client(chain, relays), do: Drand.Client.new!(chain: chain, relays: List.wrap(relays))

  @doc "Relays not skipped, saying on stderr which ones are left out of a test."
  def reachable(relays, test) do
    {skipped, kept} = Enum.split_with(relays, &skipped?/1)

    for relay <- skipped,
        do:
          IO.puts(
            :stderr,
            "\n#{test}: leaving out #{relay.url} (#{relay.api}): #{skip_reason(relay)}"
          )

    kept
  end
end

for {network, chains} <- [
      mainnet: Drand.LiveTest.Helpers.mainnet(),
      testnet: Drand.LiveTest.Helpers.testnet()
    ] do
  defmodule Module.concat(Drand.LiveTest, Macro.camelize(Atom.to_string(network))) do
    use ExUnit.Case, async: true

    import Drand.LiveTest.Helpers

    alias Drand.{ChainInfo, HTTP, Relay, Verify}

    @moduletag :live
    @moduletag timeout: 300_000

    for {name, chain, relays} <- chains, relay <- relays do
      @name name
      @chain chain
      @relay relay
      @label "#{name} via #{relay.url} (#{relay.api})"

      if skipped?(relay), do: @tag(skip: skip_reason(relay))

      test "#{@label}: round 1, a historic round and a run match the captures and verify" do
        client = client(@chain, @relay)
        captured = captured(@name)

        for round <- [1, 1_000_000, historic(@name)] do
          assert Drand.get(client, round) == {:ok, captured[round]}, "round #{round}"
        end

        start = run_start(@name)

        run =
          for round <- start..(start + 4) do
            assert {:ok, beacon} = Drand.get(client, round)
            assert beacon == captured[round]
            beacon
          end

        assert Verify.verify_chain(@chain, run) == :ok
      end

      if skipped?(relay), do: @tag(skip: skip_reason(relay))

      test "#{@label}: latest is fresh and verifies" do
        client = client(@chain, @relay)
        assert {:ok, beacon} = Drand.latest(client, max_lag: 2)
        assert {:ok, ^beacon} = Drand.get(client, beacon.round)
        assert Drand.verify(client, beacon) == :ok
      end

      if skipped?(relay), do: @tag(skip: skip_reason(relay))

      test "#{@label}: chain info parses to the pinned chain" do
        url = Relay.info_url(@relay, ChainInfo.hex_hash(@chain))
        assert {:ok, body} = HTTP.get(url, [])
        assert ChainInfo.from_map(body) == {:ok, @chain}

        # The same through an upper-case chain hash, which relays accept too.
        upper = Relay.info_url(@relay, String.upcase(ChainInfo.hex_hash(@chain)))
        assert {:ok, ^body} = HTTP.get(upper, [])
      end

      if skipped?(relay), do: @tag(skip: skip_reason(relay))

      test "#{@label}: the transport's bounds never stop a real relay" do
        hex = ChainInfo.hex_hash(@chain)

        for url <- [Relay.info_url(@relay, hex), Relay.round_url(@relay, hex, 1)] do
          assert {:ok, %{}} = HTTP.get(url, req_options: [compressed: true])
          assert HTTP.get(url, max_body_bytes: 64) == {:error, :body_too_large}
        end
      end
    end

    for {name, chain, relays} <- chains do
      @name name
      @chain chain
      @relays relays

      test "#{name}: every relay and API serves the same bytes for the same rounds" do
        relays = reachable(@relays, "#{@name} agreement")
        assert length(relays) >= 2

        # A recent round every relay has, and one from the sweep.
        {:ok, latest} = Drand.latest(client(@chain, relays))
        rounds = [latest.round - 5, historic(@name)]

        for round <- rounds do
          answers =
            for relay <- relays do
              assert {:ok, beacon} = Drand.get(client(@chain, relay), round),
                     "#{relay.url} (#{relay.api}) round #{round}"

              {relay, beacon}
            end

          [{_, first} | _] = answers

          for {relay, beacon} <- answers,
              do: assert(beacon == first, "#{relay.url} (#{relay.api}) differs at #{round}")
        end
      end

      test "#{name}: the default relay list bootstraps from the chain hash and stays fresh" do
        relays = reachable(Enum.uniq_by(@relays, & &1.url), "#{@name} bootstrap")
        hex = ChainInfo.hex_hash(@chain)

        for hash <- [hex, String.upcase(hex), @chain.chain_hash] do
          assert {:ok, client} = Drand.Client.new(chain_hash: hash, relays: relays)
          assert client.chain == @chain
        end

        client = client(@chain, relays)
        assert {:ok, beacon} = Drand.latest(client, max_lag: 2)
        assert (Drand.round_at(client) - beacon.round) in 0..2
      end
    end
  end
end

defmodule Drand.LiveTest.Other do
  use ExUnit.Case, async: true

  import Drand.LiveTest.Helpers

  alias Drand.{ChainInfo, Chains, Client, HTTP, Relay, Watcher}
  alias Drand.Test.Vectors

  @moduletag :live
  @moduletag timeout: 120_000

  @unsupported "bls-bn254-unchained-on-g1"

  for {name, relays} <- [
        {"mainnet-evmnet", Chains.mainnet_relays()},
        {"testnet-evmnet-t", Chains.testnet_relays()}
      ] do
    @name name
    @relays relays

    test "#{name}, whose scheme cannot be verified, is refused cleanly by every relay" do
      relays = reachable(@relays, @name)
      hash = Vectors.sweep(@name)["chain_hash"]

      assert Client.new(chain_hash: hash, relays: relays) ==
               {:error, {:unsupported_scheme, @unsupported}}

      # Its info still parses, so its timing is usable.
      for relay <- relays do
        assert {:ok, body} = HTTP.get(Relay.info_url(relay, hash), [])
        assert {:ok, %ChainInfo{scheme: @unsupported} = info} = ChainInfo.from_map(body)
        assert Drand.round_at(info) > 1_000_000

        client = %Client{chain: info, relays: [relay]}
        assert Drand.latest(client) == {:error, {:unsupported_scheme, @unsupported}}
      end
    end
  end

  test "Cloudflare serves only the v1 API, as Drand.Chains assumes" do
    for relay <- reachable(Chains.mainnet_relays() ++ Chains.testnet_relays(), "v1 only"),
        relay.api == :v1 do
      chain =
        if relay in Chains.mainnet_relays(),
          do: Chains.quicknet(),
          else: Chains.testnet_quicknet()

      v2 = Relay.info_url(%{relay | api: :v2}, ChainInfo.hex_hash(chain))
      assert HTTP.get(v2, []) == {:error, {:http_status, 404}}, relay.url
    end
  end

  test "a round that cannot exist yet is refused without asking a relay" do
    client = Client.new!(chain: Chains.quicknet())
    round = Drand.round_at(client) + 1000
    assert {:error, {:future_round, ^round, _}} = Drand.get(client, round)
  end

  test "the watcher delivers consecutive quicknet rounds" do
    client = Client.new!(chain: Chains.quicknet())
    assert [a, b] = client |> Watcher.stream() |> Enum.take(2)
    assert b.round == a.round + 1
  end
end
