defmodule Drand.LiveTest do
  # Calls the public relays. Excluded by default; run with `mix test.live`.
  use ExUnit.Case, async: true

  @moduletag :live

  alias Drand.{Chains, Watcher}

  for {name, chain} <- [quicknet: Chains.quicknet(), default: Chains.default()],
      relay <- Chains.mainnet_relays() do
    @chain chain
    @relay relay
    test "#{name} latest is fresh and verifies via #{relay.url} (#{relay.api})" do
      client = Drand.Client.new!(chain: @chain, relays: [@relay])
      assert {:ok, beacon} = Drand.latest(client, max_lag: 2)
      assert {:ok, ^beacon} = Drand.get(client, beacon.round)
    end
  end

  test "testnet chains verify" do
    for chain <- [Chains.testnet_quicknet(), Chains.testnet_default()] do
      client = Drand.Client.new!(chain: chain, relays: Chains.testnet_relays())
      assert {:ok, _} = Drand.latest(client, max_lag: 2)
    end
  end

  test "a client can bootstrap from a pinned chain hash" do
    assert {:ok, client} = Drand.Client.new(chain_hash: Chains.quicknet().chain_hash)
    assert client.chain == Chains.quicknet()
  end

  test "the watcher delivers consecutive quicknet rounds" do
    client = Drand.Client.new!(chain: Chains.quicknet())
    assert [a, b] = client |> Watcher.stream() |> Enum.take(2)
    assert b.round == a.round + 1
  end
end
