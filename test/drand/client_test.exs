defmodule Drand.ClientTest do
  use ExUnit.Case, async: true

  alias Drand.{ChainInfo, Chains, Client, Relay}
  alias Drand.Test.Fixtures.StubTransport

  @hex ChainInfo.hex_hash(Chains.quicknet())

  defp new(routes, opts) do
    respond = fn url -> Map.get(routes, url, {:error, {:http_status, 404}}) end

    Client.new(
      [
        relays: ["https://one.example", {"https://two.example", :v1}],
        transport: StubTransport,
        transport_opts: [respond: respond]
      ] ++ opts
    )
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

  test "with :chain_hash, accepts the first relay info that hashes to it" do
    routes = %{
      "https://one.example/v2/chains/#{@hex}/info" => {:error, {:http_status, 503}},
      "https://two.example/#{@hex}/info" => {:ok, ChainInfo.to_map(Chains.quicknet())}
    }

    assert {:ok, client} = new(routes, chain_hash: @hex)
    assert client.chain == Chains.quicknet()
    assert {:ok, _} = new(routes, chain_hash: Chains.quicknet().chain_hash)
  end

  test "with :chain_hash, refuses info for another chain or info that does not check out" do
    routes = %{
      "https://one.example/v2/chains/#{@hex}/info" => {:ok, ChainInfo.to_map(Chains.default())},
      "https://two.example/#{@hex}/info" => {:ok, %{"period" => 3}}
    }

    assert {:error,
            {:all_relays_failed,
             [
               {"https://one.example", {:wrong_chain, _}},
               {"https://two.example", {:invalid_field, :public_key}}
             ]}} =
             new(routes, chain_hash: @hex)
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

    assert Client.new(chain: Chains.quicknet(), transport: NoSuchModule) ==
             {:error, {:invalid_transport, NoSuchModule}}

    assert Client.new(chain: Chains.quicknet(), transport: "Drand.HTTP") ==
             {:error, {:invalid_transport, "Drand.HTTP"}}

    assert {:ok, %Client{relays: [%Relay{api: :v1}]}} =
             Client.new(chain: Chains.quicknet(), relays: [{"https://x.example", :v1}])
  end

  test "new!/1 raises on error" do
    assert %Client{} = Client.new!(chain: Chains.quicknet())
    assert_raise ArgumentError, ~r/missing_root_of_trust/, fn -> Client.new!([]) end
  end
end
