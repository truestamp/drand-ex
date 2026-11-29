defmodule DrandTest do
  use ExUnit.Case, async: true
  doctest Drand

  alias Drand.{Beacon, Chains}
  import Drand.Test.Fixtures

  @hex Drand.ChainInfo.hex_hash(Chains.quicknet())

  describe "get/2" do
    test "fetches and verifies a round from the first relay that answers" do
      raw = quicknet_round()

      client =
        stub_client(%{
          "one.example" => {:error, {:http_status, 500}},
          "two.example" => {:ok, raw}
        })

      assert {:ok, %Beacon{round: round}} = Drand.get(client, raw["round"])
      assert round == raw["round"]
      assert_received {:requested, "https://one.example/v2/chains/" <> _}
      assert_received {:requested, "https://two.example/v2/chains/" <> _}
    end

    test "skips a relay serving a round that does not verify" do
      raw = quicknet_round()
      forged = %{raw | "signature" => quicknet_round(1)["signature"]}
      client = stub_client(%{"one.example" => {:ok, forged}, "two.example" => {:ok, raw}})

      assert {:ok, _} = Drand.get(client, raw["round"])
    end

    test "skips a relay answering with another round, even a valid one" do
      asked = quicknet_round(0)["round"]
      other = quicknet_round(1)
      client = stub_client(%{"one.example" => {:ok, other}, "two.example" => {:ok, other}})

      assert {:error, {:all_relays_failed, [{_, mismatch}, {_, mismatch}]}} =
               Drand.get(client, asked)

      assert mismatch == {:round_mismatch, expected: asked, got: other["round"]}
    end

    test "reports every relay's failure when none succeeds" do
      client =
        stub_client(%{
          "one.example" => {:ok, %{"round" => "x"}},
          "two.example" => {:error, :timeout}
        })

      assert Drand.get(client, 5) ==
               {:error,
                {:all_relays_failed,
                 [
                   {"https://one.example", {:invalid_field, :round}},
                   {"https://two.example", :timeout}
                 ]}}
    end
  end

  describe "latest/2" do
    test "requests the latest round" do
      client = stub_client(%{"rounds/latest" => {:ok, quicknet_round()}})
      assert {:ok, %Beacon{}} = Drand.latest(client)
      assert_received {:requested, url}
      assert url == "https://one.example/v2/chains/#{@hex}/rounds/latest"
    end

    test "with :max_lag, skips relays whose latest round is too old" do
      raw = quicknet_round()
      now = Drand.round_time(Chains.quicknet(), raw["round"] + 10)
      client = stub_client(%{"rounds/latest" => {:ok, raw}})

      assert {:ok, _} = Drand.latest(client, max_lag: 10, now: now)

      assert {:error, {:all_relays_failed, [{_, stale}, {_, stale}]}} =
               Drand.latest(client, max_lag: 9, now: now)

      assert stale == {:stale, raw["round"], raw["round"] + 10}
    end
  end

  test "info/1 and verify/2 work from a client or chain info" do
    client = Drand.Client.new!(chain: Chains.quicknet())
    {:ok, beacon} = Beacon.from_map(quicknet_round())

    assert Drand.info(client) == Chains.quicknet()
    assert Drand.verify(client, beacon) == :ok
    assert Drand.verify(Chains.quicknet(), beacon) == :ok
    assert {:error, _} = Drand.verify(Chains.default(), beacon)
  end

  test "new/1 builds a client" do
    assert {:ok, %Drand.Client{}} = Drand.new(chain: Chains.default())
  end

  test "round_at/2 and round_time/2 agree with live rounds" do
    raw = quicknet_round()
    time = Drand.round_time(Chains.quicknet(), raw["round"])
    assert Drand.round_at(Chains.quicknet(), time) == raw["round"]
    assert Drand.round_at(Chains.quicknet(), DateTime.add(time, 2)) == raw["round"]
    assert Drand.round_at(Chains.quicknet(), DateTime.add(time, 3)) == raw["round"] + 1
    assert Drand.round_at(Chains.quicknet()) > raw["round"]
  end
end
