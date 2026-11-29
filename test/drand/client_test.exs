defmodule Drand.ClientTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  doctest Drand.Chains

  alias Drand.{Beacon, ChainInfo, Chains, Client, Relay}
  alias Drand.Test.Fixtures.StubTransport

  import Drand.Test.Fixtures,
    only: [
      evmnet_info_v1: 0,
      info_map: 2,
      quicknet_round: 0,
      stub_client: 1,
      stub_client: 2,
      unpinned_chain: 0
    ]

  @unpinned unpinned_chain()
  @hex ChainInfo.hex_hash(@unpinned)

  defp new(routes, opts) do
    respond = fn url -> Map.get(routes, url, {:error, {:http_status, 404}}) end

    Client.new(
      [
        relays: ["https://one.example", {"https://two.example", :v1}],
        transport: StubTransport,
        transport_opts: [respond: respond, notify: self()]
      ] ++ opts
    )
  end

  defp info_routes(hex, one, two) do
    %{
      "https://one.example/v2/chains/#{hex}/info" => one,
      "https://two.example/#{hex}/info" => two
    }
  end

  test "defaults to the mainnet relays and the Req transport" do
    assert {:ok, client} = Client.new(chain: Chains.quicknet())
    assert client.relays == Chains.mainnet_relays()
    assert client.transport == Drand.HTTP
  end

  test "lists the public testnet relays" do
    assert [%Relay{url: "https://pl-us.testnet.drand.sh", api: :v2} | _] = Chains.testnet_relays()
  end

  test "requires a root of trust" do
    assert Client.new([]) == {:error, :missing_root_of_trust}
    assert Client.new(chain: :quicknet) == {:error, {:invalid_chain, :quicknet}}

    assert {:error, {:chain_hash_mismatch, _}} =
             Client.new(chain: %{Chains.quicknet() | period: 9})
  end

  test "with :chain, refuses timing that would alias a pinned chain's" do
    quicknet = Chains.quicknet()

    assert Client.new(chain: %{quicknet | period: quicknet.period + 2 ** 32}) ==
             {:error, {:invalid_field, :period}}

    assert Client.new(chain: %{quicknet | genesis_time: quicknet.genesis_time + 2 ** 64}) ==
             {:error, {:invalid_field, :genesis_time}}
  end

  test "with :chain, :chain_hash is ignored" do
    assert {:ok, client} =
             new(%{}, chain: Chains.quicknet(), chain_hash: String.duplicate("ab", 32))

    assert client.chain == Chains.quicknet()
    refute_received {:requested, _}
  end

  describe "with the chain hash of a chain in Drand.Chains" do
    test "uses the pinned info and makes no request" do
      for chain <- [
            Chains.quicknet(),
            Chains.default(),
            Chains.testnet_quicknet(),
            Chains.testnet_default()
          ],
          hash <- [
            chain.chain_hash,
            ChainInfo.hex_hash(chain),
            String.upcase(ChainInfo.hex_hash(chain))
          ] do
        assert {:ok, client} = new(%{}, chain_hash: hash)
        assert client.chain == chain
      end

      refute_received {:requested, _}
    end

    test "ignores what relays say, so forged timing or a swapped scheme never reaches the client" do
      quicknet = Chains.quicknet()
      hex = ChainInfo.hex_hash(quicknet)

      for forged <- [
            info_map(quicknet, %{"period" => quicknet.period + 2 ** 32}),
            info_map(quicknet, %{"genesis_time" => quicknet.genesis_time + 2 ** 64}),
            info_map(quicknet, %{"scheme" => "bls-unchained-on-g1"})
          ] do
        assert {:ok, client} =
                 new(info_routes(hex, {:ok, forged}, {:ok, forged}), chain_hash: hex)

        assert client.chain == quicknet
      end

      refute_received {:requested, _}
    end
  end

  describe "with the chain hash of any other chain" do
    test "accepts the first relay info that hashes to it" do
      routes = info_routes(@hex, {:error, {:http_status, 503}}, {:ok, info_map(@unpinned, %{})})

      assert {:ok, client} = new(routes, chain_hash: @hex)
      assert client.chain == @unpinned
      assert_received {:requested, "https://one.example/v2/chains/" <> _}
      assert_received {:requested, "https://two.example/" <> _}

      assert {:ok, %Client{chain: @unpinned}} = new(routes, chain_hash: @unpinned.chain_hash)
      assert {:ok, %Client{chain: @unpinned}} = new(routes, chain_hash: String.upcase(@hex))
    end

    test "refuses info for another chain or info that does not check out" do
      routes =
        info_routes(@hex, {:ok, ChainInfo.to_map(Chains.default())}, {:ok, %{"period" => 3}})

      assert {:error,
              {:all_relays_failed,
               [
                 {"https://one.example", {:wrong_chain, _}},
                 {"https://two.example", {:invalid_field, :public_key}}
               ]}} =
               new(routes, chain_hash: @hex)
    end

    test "skips a relay serving timing that only matches the hash by truncation" do
      for forged <- [
            info_map(@unpinned, %{"period" => @unpinned.period + 2 ** 32}),
            info_map(@unpinned, %{"genesis_time" => @unpinned.genesis_time - 2 ** 64})
          ] do
        routes = info_routes(@hex, {:ok, forged}, {:ok, info_map(@unpinned, %{})})
        assert {:ok, %Client{chain: @unpinned}} = new(routes, chain_hash: @hex)

        routes = info_routes(@hex, {:ok, forged}, {:ok, forged})

        assert {:error,
                {:all_relays_failed, [{_, {:invalid_field, _}}, {_, {:invalid_field, _}}]}} =
                 new(routes, chain_hash: @hex)
      end
    end

    test "skips a relay naming a scheme whose key size does not fit" do
      swapped = info_map(@unpinned, %{"scheme" => "pedersen-bls-chained"})
      routes = info_routes(@hex, {:ok, swapped}, {:ok, info_map(@unpinned, %{})})
      assert {:ok, %Client{chain: @unpinned}} = new(routes, chain_hash: @hex)
    end
  end

  describe "an unsupported scheme" do
    setup do
      {:ok, evmnet} = ChainInfo.from_map(evmnet_info_v1())
      %{evmnet: evmnet, hex: ChainInfo.hex_hash(evmnet)}
    end

    test "is refused with :chain", %{evmnet: evmnet} do
      assert new(%{}, chain: evmnet) ==
               {:error, {:unsupported_scheme, "bls-bn254-unchained-on-g1"}}

      refute_received {:requested, _}
    end

    test "is refused with :chain_hash when every relay names it", %{evmnet: evmnet, hex: hex} do
      routes = info_routes(hex, {:ok, ChainInfo.to_map(evmnet)}, {:ok, evmnet_info_v1()})

      assert new(routes, chain_hash: hex) ==
               {:error, {:unsupported_scheme, "bls-bn254-unchained-on-g1"}}
    end

    test "is one relay's failure when the relays disagree", %{evmnet: evmnet, hex: hex} do
      routes = info_routes(hex, {:ok, ChainInfo.to_map(evmnet)}, {:error, {:http_status, 404}})

      assert new(routes, chain_hash: hex) ==
               {:error,
                {:all_relays_failed,
                 [
                   {"https://one.example", {:unsupported_scheme, "bls-bn254-unchained-on-g1"}},
                   {"https://two.example", {:http_status, 404}}
                 ]}}

      routes =
        info_routes(
          hex,
          {:ok, ChainInfo.to_map(evmnet)},
          {:ok, %{evmnet_info_v1() | "schemeID" => "other"}}
        )

      assert {:error, {:all_relays_failed, [_, {_, {:unsupported_scheme, "other"}}]}} =
               new(routes, chain_hash: hex)
    end

    test "named by one relay does not stop another relay's supported info" do
      unsupported = info_map(@unpinned, %{"scheme" => "made-up"})
      routes = info_routes(@hex, {:ok, unsupported}, {:ok, info_map(@unpinned, %{})})
      assert {:ok, %Client{chain: @unpinned}} = new(routes, chain_hash: @hex)
    end
  end

  test "rejects a malformed chain hash" do
    assert new(%{}, chain_hash: String.duplicate("z", 64)) ==
             {:error, {:invalid_chain_hash, String.duplicate("z", 64)}}

    assert new(%{}, chain_hash: "abc") == {:error, {:invalid_chain_hash, "abc"}}
  end

  test "validates relays and transport" do
    assert Client.new(chain: Chains.quicknet(), relays: []) == {:error, {:invalid_relays, []}}

    assert Client.new(chain: Chains.quicknet(), relays: ["https://ok.example", "nope"]) ==
             {:error, {:invalid_relay, {"nope", :v2}}}

    assert Client.new(chain: Chains.quicknet(), relays: ["http://", "https://api.drand.sh"]) ==
             {:error, {:invalid_relay, {"http://", :v2}}}

    assert Client.new(chain: Chains.quicknet(), relays: ["https://u:secret@api.drand.sh"]) ==
             {:error, {:invalid_relay, {"https://[redacted]@api.drand.sh", :v2}}}

    assert Client.new(chain: Chains.quicknet(), transport: NoSuchModule) ==
             {:error, {:invalid_transport, NoSuchModule}}

    assert Client.new(chain: Chains.quicknet(), transport: Enum) ==
             {:error, {:invalid_transport, Enum}}

    assert Client.new(chain: Chains.quicknet(), transport: "Drand.HTTP") ==
             {:error, {:invalid_transport, "Drand.HTTP"}}

    assert {:ok, %Client{relays: [%Relay{api: :v1}]}} =
             Client.new(chain: Chains.quicknet(), relays: [{"https://x.example", :v1}])
  end

  test "new!/1 raises on error, without echoing relay credentials" do
    assert %Client{} = Client.new!(chain: Chains.quicknet())
    assert_raise ArgumentError, ~r/missing_root_of_trust/, fn -> Client.new!([]) end

    error =
      assert_raise ArgumentError, fn ->
        Client.new!(chain: Chains.quicknet(), relays: ["https://u:secret@x.example?q"])
      end

    refute error.message =~ "secret"

    for password <- ["se#cret", "se?cret", "se/cret"] do
      relays = ["https://u:#{password}@x.example"]

      assert Client.new(chain: Chains.quicknet(), relays: relays) ==
               {:error, {:invalid_relay, {"https://[redacted]@x.example", :v2}}}

      error =
        assert_raise ArgumentError, fn ->
          Client.new!(chain: Chains.quicknet(), relays: relays)
        end

      refute error.message =~ "cret"
    end
  end

  test "inspect/2 leaves out the transport options, which may hold credentials" do
    opts = [req_options: [headers: [{"authorization", "Bearer s3cret-token"}]]]
    client = Client.new!(chain: Chains.quicknet(), transport_opts: opts)

    refute inspect(client) =~ "s3cret-token"
    refute inspect(%{wrapped: [client]}, limit: :infinity) =~ "s3cret-token"
    assert inspect(client) =~ "#Drand.Client<"
    assert client.transport_opts == opts
  end

  describe "a misbehaving transport" do
    defp failing(respond) do
      stub_client([], relays: ["https://one.example"])
      |> Map.put(:transport_opts, respond: fn _url -> respond.() end)
    end

    test "fails only its own relay, whatever it does" do
      cases = [
        {fn -> raise "boom" end, {:transport_raised, %RuntimeError{message: "boom"}}},
        {fn -> throw(:oops) end, {:transport_raised, {:throw, :oops}}},
        {fn -> exit(:gone) end, {:transport_raised, {:exit, :gone}}},
        {fn -> nil end, {:invalid_transport_result, nil}},
        {fn -> :ok end, {:invalid_transport_result, :ok}},
        {fn -> {:ok, "str"} end, {:invalid_transport_result, {:ok, "str"}}},
        {fn -> {:ok, [1]} end, {:invalid_transport_result, {:ok, [1]}}},
        {fn -> {:error, :a, :b} end, {:invalid_transport_result, {:error, :a, :b}}}
      ]

      for {respond, reason} <- cases do
        assert Drand.get(failing(respond), 1) ==
                 {:error, {:all_relays_failed, [{"https://one.example", reason}]}}
      end
    end

    test "catches a GenServer call timeout inside the transport" do
      respond = fn -> GenServer.call(spawn(fn -> Process.sleep(1_000) end), :hi, 10) end

      assert {:error, {:all_relays_failed, [{_, {:transport_raised, {:exit, {:timeout, _}}}}]}} =
               Drand.get(failing(respond), 1)
    end

    test "still lets the next relay answer, and its round is verified" do
      round = quicknet_round()

      respond = fn
        "https://one.example" <> _ -> raise "rate limiter bug"
        "https://two.example" <> _ -> {:ok, round}
      end

      client = stub_client([], transport_opts: [respond: respond])
      assert {:ok, %Beacon{round: 1}} = Drand.get(client, 1)

      forged = %{round | "signature" => String.duplicate("ab", 48)}

      respond = fn
        "https://one.example" <> _ -> raise "rate limiter bug"
        "https://two.example" <> _ -> {:ok, forged}
      end

      client = stub_client([], transport_opts: [respond: respond])

      assert {:error, {:all_relays_failed, [{_, {:transport_raised, _}}, {_, reason}]}} =
               Drand.get(client, 1)

      refute match?({:transport_raised, _}, reason)
    end

    test "cannot crash new/1 fetching chain info" do
      opts = [
        chain_hash: @hex,
        relays: ["https://one.example", {"https://two.example", :v1}],
        transport: StubTransport,
        transport_opts: [respond: fn _url -> nil end]
      ]

      assert Client.new(opts) ==
               {:error,
                {:all_relays_failed,
                 [
                   {"https://one.example", {:invalid_transport_result, nil}},
                   {"https://two.example", {:invalid_transport_result, nil}}
                 ]}}
    end

    test "has its reasons bounded in size" do
      huge = String.duplicate("x", 1_000_000)

      for respond <- [fn -> {:error, huge} end, fn -> raise huge end, fn -> {:ok, huge} end] do
        assert {:error, {:all_relays_failed, [{_, {:truncated, description}}]}} =
                 Drand.get(failing(respond), 1)

        assert byte_size(description) <= 1024
      end

      assert {:error, {:all_relays_failed, [{_, {:http_status, 503}}]}} =
               Drand.get(failing(fn -> {:error, {:http_status, 503}} end), 1)
    end
  end

  describe "first_ok/3" do
    test "contains a raise, throw or exit in the function that accepts a body" do
      client = stub_client([{"", {:ok, %{}}}])
      url = &"#{&1.url}/x"

      for {accept, reason} <- [
            {fn _ -> raise "bug" end, {:raised, %RuntimeError{message: "bug"}}},
            {fn _ -> throw(:bug) end, {:raised, {:throw, :bug}}},
            {fn _ -> exit(:bug) end, {:raised, {:exit, :bug}}},
            {fn _ -> :bad end, {:raised, %CaseClauseError{term: :bad}}}
          ] do
        assert Client.first_ok(client, url, accept) ==
                 {:error,
                  {:all_relays_failed,
                   [{"https://one.example", reason}, {"https://two.example", reason}]}}
      end

      assert Client.first_ok(client, url, &{:ok, &1}) == {:ok, %{}}
    end
  end

  property "no transport result can crash a call" do
    check all(
            result <-
              one_of([term(), tuple({constant(:ok), term()}), tuple({constant(:error), term()})])
          ) do
      client = stub_client([], transport_opts: [respond: fn _ -> result end])
      assert {:error, {:all_relays_failed, [_, _]}} = Drand.get(client, 1)
    end
  end
end
