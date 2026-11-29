defmodule Drand.FuzzTest do
  # Property and fuzz tests across the public API: arbitrary input never
  # raises where the API promises a tagged tuple, encodings round-trip, and
  # timing holds over the whole range of rounds and chain parameters.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Drand.Test.Fixtures

  alias Drand.{Beacon, ChainInfo, Chains, Client, Relay, Verify}
  alias Drand.Test.Fixtures.StubTransport
  alias Drand.Test.Vectors

  @max_round 2 ** 64 - 1
  @min_int64 -(2 ** 63)
  @max_int64 2 ** 63 - 1
  @max_period 2 ** 32 - 1
  # The Unix seconds DateTime can represent: -9999-01-01 to 9999-12-31.
  @min_unix -377_705_116_800
  @max_unix 253_402_300_799

  @beacon_keys ~w(round signature previous_signature randomness)
  @info_keys ~w(public_key period genesis_time genesis_seed chain_hash scheme beacon_id
                groupHash hash schemeID metadata)

  @genuine Vectors.genuine()
  @info_maps for {name, doc} <- Vectors.sweep(),
                 info <- [Vectors.pinned(name)],
                 info != nil,
                 shape <- ["v1", "v2"],
                 do: {info, doc["info"][shape]}

  ## Generators

  defp hex_string do
    gen all bytes <- binary(max_length: 100), upper <- boolean() do
      Base.encode16(bytes, case: if(upper, do: :upper, else: :lower))
    end
  end

  defp json_leaf do
    one_of([
      integer(),
      integer(-(2 ** 70)..(2 ** 70)),
      member_of([0, 1, -1, @max_round, @max_round + 1, @max_period + 1, @min_int64 - 1]),
      float(),
      boolean(),
      constant(nil),
      string(:printable, max_length: 20),
      hex_string()
    ])
  end

  defp json_key,
    do: one_of([member_of(@beacon_keys ++ @info_keys), string(:printable, max_length: 8)])

  # Any term JSON can decode to, with drand's field names as likely keys.
  defp json_term do
    tree(json_leaf(), fn child ->
      one_of([list_of(child, max_length: 4), map_of(json_key(), child, max_length: 6)])
    end)
  end

  # One to three edits to a map: a field set to any JSON term, or removed.
  defp edited(map, keys) do
    edit =
      one_of([
        tuple({constant(:put), member_of(keys), json_term()}),
        tuple({constant(:delete), member_of(keys)})
      ])

    gen all edits <- list_of(edit, min_length: 1, max_length: 3) do
      Enum.reduce(edits, map, fn
        {:put, key, value}, acc -> Map.put(acc, key, value)
        {:delete, key}, acc -> Map.delete(acc, key)
      end)
    end
  end

  # Chain timing anywhere in the ranges ChainInfo allows, weighted towards
  # real-looking values.
  defp timing do
    gen all period <- one_of([integer(1..60), integer(1..@max_period)]),
            genesis <-
              one_of([integer(1_500_000_000..1_800_000_000), integer(@min_int64..@max_int64)]) do
      %{Chains.quicknet() | period: period, genesis_time: genesis}
    end
  end

  ## from_map

  property "Beacon.from_map/1 returns a tagged tuple for any JSON term" do
    check all term <-
                one_of([json_term(), optional_map(Map.new(@beacon_keys, &{&1, json_leaf()}))]),
              max_runs: 500 do
      case Beacon.from_map(term) do
        {:ok, %Beacon{} = beacon} ->
          assert beacon.round in 1..@max_round
          assert beacon.randomness == :crypto.hash(:sha256, beacon.signature)
          assert Beacon.from_map(Beacon.to_map(beacon)) == {:ok, beacon}

        {:error, reason} ->
          assert reason == :randomness_mismatch or match?({:invalid_field, _}, reason)
      end
    end
  end

  property "ChainInfo.from_map/1 returns a tagged tuple for any JSON term" do
    check all term <- one_of([json_term(), optional_map(Map.new(@info_keys, &{&1, json_leaf()}))]),
              max_runs: 500 do
      case ChainInfo.from_map(term) do
        {:ok, info} -> assert ChainInfo.from_map(ChainInfo.to_map(info)) == {:ok, info}
        {:error, _reason} -> :ok
      end
    end
  end

  property "an edited genuine round parses to the same round, or one that fails to verify" do
    check all {label, info, beacon} <- member_of(@genuine),
              raw <-
                member_of([
                  Beacon.to_map(beacon),
                  Map.delete(Beacon.to_map(beacon), "randomness")
                ]),
              map <- edited(raw, @beacon_keys),
              max_runs: 500 do
      case Beacon.from_map(map) do
        {:ok, ^beacon} -> :ok
        {:ok, other} -> assert {:error, _} = Verify.verify(info, other), label
        {:error, _} -> :ok
      end
    end
  end

  property "edited genuine chain info under the same chain hash differs at most in the scheme" do
    check all {pinned, map} <- member_of(@info_maps),
              map <- edited(map, @info_keys),
              max_runs: 500 do
      case ChainInfo.from_map(map) do
        {:ok, %ChainInfo{chain_hash: hash} = info} when hash == pinned.chain_hash ->
          # The chain hash commits to everything except the scheme (see
          # ChainInfo's moduledoc), and to "default" and "" alike.
          assert Map.drop(info, [:scheme, :beacon_id]) == Map.drop(pinned, [:scheme, :beacon_id])
          assert id(info.beacon_id) == id(pinned.beacon_id)

        {:ok, info} ->
          assert info.chain_hash == ChainInfo.hash(info)

        {:error, _} ->
          :ok
      end
    end
  end

  defp id("default"), do: ""
  defp id(beacon_id), do: beacon_id

  ## Round trips

  property "any well-formed beacon round-trips through to_map/1 and from_map/1" do
    check all round <- one_of([positive_integer(), integer(1..@max_round)]),
              signature <- binary(min_length: 1, max_length: 96),
              previous <- one_of([constant(nil), binary(min_length: 1, max_length: 96)]) do
      beacon = %Beacon{
        round: round,
        signature: signature,
        previous_signature: previous,
        randomness: Beacon.randomness(signature)
      }

      map = Beacon.to_map(beacon)
      assert Beacon.from_map(map) == {:ok, beacon}
      # The v2 shape: no randomness, derived on parsing.
      assert Beacon.from_map(Map.delete(map, "randomness")) == {:ok, beacon}
    end
  end

  test "every genuine round and chain round-trips" do
    for {_label, info, beacon} <- @genuine do
      assert Beacon.from_map(Beacon.to_map(beacon)) == {:ok, beacon}

      if info.chain_hash != <<0::256>>,
        do: assert(ChainInfo.from_map(ChainInfo.to_map(info)) == {:ok, info})
    end
  end

  ## Timing

  property "round_time/2 is exact or out of range for every round in 1..2^64-1" do
    check all chain <- timing(),
              round <-
                one_of([
                  integer(1..@max_round),
                  positive_integer(),
                  # A round whose time DateTime can represent, when there is one.
                  map(
                    integer(@min_unix..@max_unix),
                    &(div(&1 - chain.genesis_time, chain.period) + 1)
                  )
                ]),
              round >= 1,
              max_runs: 500 do
      unix = chain.genesis_time + (round - 1) * chain.period

      case Drand.round_time(chain, round) do
        {:ok, time} ->
          assert DateTime.to_unix(time) == unix
          assert Drand.round_at(chain, time) == round

          if unix - 1 >= @min_unix,
            do: assert(Drand.round_at(chain, DateTime.add(time, -1)) == round - 1)

          if unix + chain.period - 1 <= @max_unix,
            do: assert(Drand.round_at(chain, DateTime.add(time, chain.period - 1)) == round)

        {:error, :out_of_range} ->
          assert unix < @min_unix or unix > @max_unix
      end
    end
  end

  property "round_at/2 never raises, is 0 only before genesis, and never decreases" do
    check all chain <- timing(),
              a <- integer(@min_unix..@max_unix),
              b <- integer(@min_unix..@max_unix),
              max_runs: 500 do
      [early, late] = Enum.sort([a, b])
      round_early = Drand.round_at(chain, DateTime.from_unix!(early))
      round_late = Drand.round_at(chain, DateTime.from_unix!(late))

      assert round_early <= round_late
      assert round_early == 0 == early < chain.genesis_time

      if round_early > 0 do
        assert round_early == div(early - chain.genesis_time, chain.period) + 1
      end
    end
  end

  property "the edges of a round are exact" do
    # Timing whose first two rounds DateTime can represent.
    check all period <- one_of([integer(1..60), integer(1..@max_period)]),
              genesis <- integer((@min_unix + 1)..(@max_unix - 2 * @max_period)),
              chain = %{Chains.quicknet() | period: period, genesis_time: genesis} do
      at = &Drand.round_at(chain, DateTime.from_unix!(&1))
      genesis = chain.genesis_time

      assert at.(genesis - 1) == 0
      assert at.(genesis) == 1
      assert at.(genesis + chain.period - 1) == 1
      assert at.(genesis + chain.period) == 2
      assert Drand.round_time(chain, 1) == DateTime.from_unix(genesis)
      assert Drand.round_time(chain, 2) == DateTime.from_unix(genesis + chain.period)
    end
  end

  test "round_at/2 at the ends of DateTime's range, for the most extreme chains" do
    for period <- [1, @max_period], genesis <- [@min_int64, 0, @max_int64] do
      chain = %{Chains.quicknet() | period: period, genesis_time: genesis}

      for unix <- [@min_unix, @max_unix] do
        expected = if unix < genesis, do: 0, else: div(unix - genesis, period) + 1
        assert Drand.round_at(chain, DateTime.from_unix!(unix)) == expected
      end

      assert Drand.round_time(chain, @max_round) == {:error, :out_of_range}
    end
  end

  ## The transport contract

  # What one relay does when asked for anything.
  defp behaviour do
    one_of([
      constant(:genuine),
      tuple({constant(:return), term()}),
      tuple({constant(:return), tuple({constant(:ok), term()})}),
      tuple({constant(:return), tuple({constant(:error), term()})}),
      tuple({constant(:raise), string(:printable, max_length: 40)}),
      tuple({constant(:throw), term()}),
      tuple({constant(:exit), term()})
    ])
  end

  defp respond(behaviours, genuine) do
    fn url ->
      index =
        url |> URI.parse() |> Map.fetch!(:host) |> String.trim_leading("r") |> String.to_integer()

      case Enum.at(behaviours, index) do
        :genuine -> {:ok, genuine}
        {:return, value} -> value
        {:raise, message} -> raise message
        {:throw, value} -> throw(value)
        {:exit, value} -> exit(value)
      end
    end
  end

  defp fuzz_client(behaviours, genuine, opts \\ []) do
    relays = for i <- 0..(length(behaviours) - 1), do: "https://r#{i}"

    Keyword.merge(
      [
        chain: Chains.quicknet(),
        relays: relays,
        transport: StubTransport,
        transport_opts: [respond: respond(behaviours, genuine)]
      ],
      opts
    )
  end

  defp assert_outcome(result, behaviours, expected) do
    case result do
      {:ok, value} ->
        assert :genuine in behaviours
        assert value == expected

      {:error, {:all_relays_failed, errors}} ->
        refute :genuine in behaviours

        assert Enum.map(errors, &elem(&1, 0)) ==
                 for(i <- 0..(length(behaviours) - 1), do: "https://r#{i}")

        for {_url, reason} <- errors, do: assert(:erlang.external_size(reason) <= 1100)
    end
  end

  property "no transport behaviour can crash get/3, latest/2 or new/1, or stop a genuine relay" do
    {:ok, round} = Beacon.from_map(quicknet_round())
    unpinned = unpinned_chain()

    check all behaviours <- list_of(behaviour(), min_length: 1, max_length: 4), max_runs: 300 do
      client = Client.new!(fuzz_client(behaviours, quicknet_round()))
      assert_outcome(Drand.get(client, 1, now: DateTime.utc_now()), behaviours, round)
      assert_outcome(Drand.latest(client), behaviours, round)

      opts =
        fuzz_client(behaviours, info_map(unpinned), chain: nil, chain_hash: unpinned.chain_hash)

      case Client.new(opts) do
        {:ok, client} -> assert_outcome({:ok, client.chain}, behaviours, unpinned)
        error -> assert_outcome(error, behaviours, unpinned)
      end
    end
  end

  ## Relay.new and Client.new

  defp url_like do
    gen all scheme <- member_of(["http", "https", "HTTPS", "ftp", "file", "", "javascript"]),
            sep <- member_of(["://", ":", ":///", "//"]),
            user <- member_of([nil, "user", "user:pw"]),
            secret <- string(:alphanumeric, min_length: 6, max_length: 10),
            host <-
              member_of(["", "relay.example", "[::1]", "127.0.0.1", "a b", "x\r\ny", "ü.example"]),
            port <- one_of([constant(nil), integer(-5..70_000)]),
            path <- member_of(["", "/", "/base", "/base/", "//", "/a?b", "/%zz"]),
            query <- member_of([nil, "", "a=1"]),
            fragment <- member_of([nil, "", "f"]),
            noise <- string(:printable, max_length: 3) do
      userinfo = if user, do: "#{user}#{secret}@", else: ""

      url =
        scheme <>
          sep <>
          userinfo <>
          host <>
          if(port, do: ":#{port}", else: "") <>
          path <>
          if(query, do: "?" <> query, else: "") <>
          if(fragment, do: "#" <> fragment, else: "") <> noise

      {url, user && String.contains?(sep, "//") && secret}
    end
  end

  property "Relay.new/1 never raises, and accepts only base URLs it can extend" do
    check all {url, secret} <-
                one_of([
                  url_like(),
                  tuple({string(:printable), constant(nil)}),
                  tuple({binary(), constant(nil)})
                ]),
              api <- member_of([:v1, :v2, :v3, nil]),
              max_runs: 1000 do
      case Relay.new({url, api}) do
        {:ok, %Relay{url: stored} = relay} ->
          uri = URI.parse(stored)
          assert uri.scheme in ["http", "https"]
          assert uri.host not in [nil, ""]
          assert uri.userinfo == nil and uri.query == nil and uri.fragment == nil
          refute String.ends_with?(stored, "/")
          assert Relay.new(relay) == {:ok, relay}

        {:error, {:invalid_relay, _}} = error ->
          if secret, do: refute(inspect(error) =~ secret)
      end

      assert {:error, {:invalid_relay, _}} = Relay.new(api)

      assert match?({:ok, _}, Relay.new(url)) or
               match?({:error, {:invalid_relay, _}}, Relay.new(url))
    end
  end

  property "Client.new/1 returns a tagged tuple for any option values" do
    option =
      one_of([
        tuple({constant(:chain), one_of([term(), constant(Chains.quicknet())])}),
        tuple({constant(:chain_hash), one_of([term(), binary(length: 32), hex_string()])}),
        tuple(
          {constant(:relays), one_of([term(), list_of(one_of([string(:printable), term()]))])}
        ),
        tuple(
          {constant(:transport), member_of([StubTransport, Enum, Drand.NoSuchModule, nil, "mod"])}
        ),
        tuple({constant(:transport_opts), term()}),
        tuple({atom(:alphanumeric), term()})
      ])

    check all opts <- list_of(option, max_length: 5), max_runs: 300 do
      # A stub transport keeps the bootstrap fetch, if any, off the network.
      opts = Keyword.put_new(opts, :transport, StubTransport)
      opts = Keyword.put(opts, :transport_opts, respond: fn _ -> {:error, :offline} end)

      case Client.new(opts) do
        {:ok, %Client{chain: %ChainInfo{}, relays: [_ | _]}} -> :ok
        {:error, _reason} -> :ok
      end
    end
  end
end
