defmodule DrandTest do
  use ExUnit.Case, async: true
  doctest Drand

  alias Drand.{Beacon, ChainInfo, Chains, Client, Relay}
  alias Drand.Test.{Fixtures.StubTransport, Vectors}
  import Drand.Test.Fixtures

  @hex ChainInfo.hex_hash(Chains.quicknet())
  @max_round 2 ** 64 - 1

  defp time_of(chain, round) do
    {:ok, time} = Drand.round_time(chain, round)
    time
  end

  describe "get/3" do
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

      assert {:ok, %Beacon{signature: sig}} = Drand.get(client, raw["round"])
      assert sig == Base.decode16!(raw["signature"], case: :lower)
      assert_received {:requested, "https://one.example/" <> _}
    end

    test "rejects a round no relay can verify" do
      raw = quicknet_round()
      forged = %{raw | "signature" => quicknet_round(1)["signature"]}
      client = stub_client(%{"one.example" => {:ok, forged}, "two.example" => {:ok, forged}})

      assert Drand.get(client, raw["round"]) ==
               {:error,
                {:all_relays_failed,
                 [
                   {"https://one.example", :verification_failed},
                   {"https://two.example", :verification_failed}
                 ]}}
    end

    test "rejects a genuine round re-encoded as an uncompressed signature" do
      raw = Enum.find(Vectors.live("mainnet-quicknet")["beacons"], &(&1["round"] == 1))
      sig = Base.encode16(uncompressed_signature(:g1), case: :lower)
      client = stub_client(%{"rounds/1" => {:ok, %{"round" => 1, "signature" => sig}}})

      assert Drand.get(client, 1) ==
               {:error,
                {:all_relays_failed,
                 [
                   {"https://one.example", :bad_signature},
                   {"https://two.example", :bad_signature}
                 ]}}

      client = stub_client(%{"rounds/1" => {:ok, Map.take(raw, ["round", "signature"])}})
      assert {:ok, %Beacon{randomness: randomness}} = Drand.get(client, 1)
      assert Base.encode16(randomness, case: :lower) == raw["randomness"]
    end

    test "skips a relay answering with another round, even a valid one" do
      asked = quicknet_round(0)["round"]
      other = quicknet_round(1)
      client = stub_client(%{"one.example" => {:ok, other}, "two.example" => {:ok, other}})

      assert {:error, {:all_relays_failed, [{_, mismatch}, {_, mismatch}]}} =
               Drand.get(client, asked)

      assert mismatch == {:round_mismatch, expected: asked, got: other["round"]}
    end

    test "checks the round before the signature" do
      asked = quicknet_round(0)["round"]
      other = %{quicknet_round(1) | "signature" => quicknet_round(2)["signature"]}
      client = stub_client(%{"one.example" => {:ok, other}, "two.example" => {:ok, other}})

      assert {:error,
              {:all_relays_failed, [{_, {:round_mismatch, _}}, {_, {:round_mismatch, _}}]}} =
               Drand.get(client, asked)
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

    test "refuses a round outside 1..2^64-1 without a request" do
      client = stub_client(%{})

      for round <- [0, -1, @max_round + 1, 2 ** 64 + 5, 1.5, "5", nil] do
        assert Drand.get(client, round) == {:error, {:invalid_round, round}}
      end

      refute_received {:requested, _}
    end

    test "refuses a round that cannot exist yet without a request" do
      raw = quicknet_round()
      now = time_of(Chains.quicknet(), raw["round"])
      # 30 seconds of skew is 10 quicknet rounds, plus the round after them.
      latest_possible = raw["round"] + 11
      client = stub_client(%{"rounds/" => {:ok, raw}})

      for round <- [latest_possible + 1, latest_possible + 1000, @max_round] do
        assert Drand.get(client, round, now: now) ==
                 {:error, {:future_round, round, latest_possible}}
      end

      refute_received {:requested, _}

      # Up to the limit, the relays are asked.
      for round <- [raw["round"] + 1, latest_possible] do
        assert {:error, {:all_relays_failed, _}} = Drand.get(client, round, now: now)
        assert_received {:requested, _}
      end
    end

    test "allows for a clock that runs slow" do
      raw = quicknet_round()
      # This machine's clock is 25 seconds behind the round's time.
      now = DateTime.add(time_of(Chains.quicknet(), raw["round"]), -25)
      client = stub_client(%{"rounds/" => {:ok, raw}})

      assert {:ok, %Beacon{}} = Drand.get(client, raw["round"], now: now)
    end

    test "before genesis, only round 1 can be asked for" do
      before = DateTime.add(time_of(Chains.quicknet(), 1), -3600)
      client = stub_client(%{})

      assert {:error, {:all_relays_failed, _}} = Drand.get(client, 1, now: before)
      assert Drand.get(client, 2, now: before) == {:error, {:future_round, 2, 1}}
    end

    test "refuses unknown and invalid options without a request" do
      client = stub_client(%{})

      for opts <- [[now: "x"], [now: ~N[2025-01-01 00:00:00]], [max_lag: 1], [:now], %{now: 1}] do
        assert {:error, {:invalid_option, _}} = Drand.get(client, 5, opts)
      end

      assert Drand.get(client, 5, now: "x") == {:error, {:invalid_option, {:now, "x"}}}
      refute_received {:requested, _}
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
      now = time_of(Chains.quicknet(), raw["round"] + 10)
      client = stub_client(%{"rounds/latest" => {:ok, raw}})

      assert {:ok, _} = Drand.latest(client, max_lag: 10, now: now)

      assert {:error, {:all_relays_failed, [{_, stale}, {_, stale}]}} =
               Drand.latest(client, max_lag: 9, now: now)

      assert stale == {:stale, raw["round"], raw["round"] + 10}
    end

    test "the first of a repeated option wins, as with Keyword.get/2" do
      raw = quicknet_round()
      now = time_of(Chains.quicknet(), raw["round"] + 10)
      client = stub_client(%{"rounds/latest" => {:ok, raw}})

      # An override in front of defaults that would turn the check off.
      assert {:error, {:all_relays_failed, _}} =
               Drand.latest(client, [max_lag: 9] ++ [max_lag: nil, now: now])

      assert {:ok, _} = Drand.latest(client, [now: now, max_lag: 10] ++ [max_lag: 9])
    end

    test "with :max_lag 0, accepts the round the clock expects" do
      raw = quicknet_round()
      client = stub_client(%{"rounds/latest" => {:ok, raw}})

      assert {:ok, _} =
               Drand.latest(client, max_lag: 0, now: time_of(Chains.quicknet(), raw["round"]))
    end

    test "with :max_lag, skips a relay whose round cannot exist yet" do
      raw = quicknet_round(3)
      assert raw["round"] == 1000
      now = DateTime.add(time_of(Chains.quicknet(), raw["round"]), -3600)
      client = stub_client(%{"rounds/latest" => {:ok, raw}})

      assert {:error, {:all_relays_failed, [{_, future}, {_, future}]}} =
               Drand.latest(client, max_lag: 2, now: now)

      assert {:future_round, round, _latest_possible} = future
      assert round == raw["round"]
    end

    test "refuses a round past 2^64-1 that borrows an old round's signature" do
      # Signed as round mod 2^64, this used to verify and pass any max_lag,
      # since the clock's round minus it is negative.
      for {chain, raw} <- [
            {Chains.quicknet(), quicknet_round()},
            {Chains.default(), default_round()}
          ],
          opts <- [[], [max_lag: 0]] do
        wrapped = %{raw | "round" => raw["round"] + 2 ** 64}
        client = stub_client(%{"rounds/latest" => {:ok, wrapped}}, chain: chain)

        assert Drand.latest(client, opts) ==
                 {:error,
                  {:all_relays_failed,
                   [
                     {"https://one.example", {:invalid_field, :round}},
                     {"https://two.example", {:invalid_field, :round}}
                   ]}}
      end
    end

    test "rejects a latest round no relay can verify" do
      raw = quicknet_round()
      forged = %{raw | "signature" => quicknet_round(1)["signature"]}
      client = stub_client(%{"rounds/latest" => {:ok, forged}})

      assert Drand.latest(client) ==
               {:error,
                {:all_relays_failed,
                 [
                   {"https://one.example", :verification_failed},
                   {"https://two.example", :verification_failed}
                 ]}}
    end

    test "refuses unknown and invalid options without a request, so a typo cannot turn off :max_lag" do
      client = stub_client(%{"rounds/latest" => {:ok, quicknet_round()}})

      for {opts, bad} <- [
            {[max_lag: -1], {:max_lag, -1}},
            {[max_lag: 1.5], {:max_lag, 1.5}},
            {[max_lag: "2"], {:max_lag, "2"}},
            {[max_lag: :infinity], {:max_lag, :infinity}},
            {[maxlag: 0], {:maxlag, 0}},
            {[max_lag: 1, now: "x"], {:now, "x"}},
            {[max_lag: 1, now: ~N[2025-01-01 00:00:00]], {:now, ~N[2025-01-01 00:00:00]}},
            {[:max_lag], :max_lag},
            {%{max_lag: 1}, %{max_lag: 1}}
          ] do
        assert Drand.latest(client, opts) == {:error, {:invalid_option, bad}}
      end

      refute_received {:requested, _}
    end

    test "max_lag: nil means off, and :now alone is accepted" do
      client = stub_client(%{"rounds/latest" => {:ok, quicknet_round()}})
      assert {:ok, _} = Drand.latest(client, max_lag: nil)
      assert {:ok, _} = Drand.latest(client, now: DateTime.utc_now())
    end
  end

  test "a hand-built client for an unsupported scheme makes no request" do
    {:ok, evmnet} = ChainInfo.from_map(evmnet_info_v1())

    client = %Client{
      chain: evmnet,
      relays: [%Relay{url: "https://one.example"}],
      transport: StubTransport,
      transport_opts: [notify: self(), respond: fn _ -> flunk("requested") end]
    }

    assert Drand.get(client, 1) == {:error, {:unsupported_scheme, "bls-bn254-unchained-on-g1"}}
    assert Drand.latest(client) == {:error, {:unsupported_scheme, "bls-bn254-unchained-on-g1"}}
    refute_received {:requested, _}
  end

  test "info/1 and verify/2 work from a client or chain info" do
    client = Drand.Client.new!(chain: Chains.quicknet())
    {:ok, beacon} = Beacon.from_map(quicknet_round())

    assert Drand.info(client) == Chains.quicknet()
    assert Drand.verify(client, beacon) == :ok
    assert Drand.verify(Chains.quicknet(), beacon) == :ok
    assert {:error, _} = Drand.verify(Chains.default(), beacon)

    assert Drand.verify(client, %{beacon | round: beacon.round + 2 ** 64}) ==
             {:error, :invalid_round}
  end

  test "new/1 builds a client" do
    assert {:ok, %Drand.Client{}} = Drand.new(chain: Chains.default())
  end

  describe "timing" do
    test "round_at/2 and round_time/2 agree with live rounds" do
      raw = quicknet_round()
      time = time_of(Chains.quicknet(), raw["round"])
      assert Drand.round_at(Chains.quicknet(), time) == raw["round"]
      assert Drand.round_at(Chains.quicknet(), DateTime.add(time, 2)) == raw["round"]
      assert Drand.round_at(Chains.quicknet(), DateTime.add(time, 3)) == raw["round"] + 1
      assert Drand.round_at(Chains.quicknet()) > raw["round"]
      assert Drand.round_at(Drand.Client.new!(chain: Chains.quicknet()), time) == raw["round"]
    end

    test "round_time/2 refuses rounds outside 1..2^64-1" do
      for round <- [0, -1, @max_round + 1, 1.5, "1"] do
        assert Drand.round_time(Chains.quicknet(), round) == {:error, {:invalid_round, round}}
      end
    end

    test "round_time/2 reports a time past DateTime's range instead of raising" do
      assert Drand.round_time(Chains.quicknet(), 83_903_165_811) ==
               {:ok, ~U[9999-12-31 23:59:57Z]}

      assert Drand.round_time(Chains.quicknet(), 83_903_165_812) == {:error, :out_of_range}
      assert Drand.round_time(Chains.quicknet(), @max_round) == {:error, :out_of_range}

      far_past = %{Chains.quicknet() | genesis_time: -(2 ** 63)}
      assert Drand.round_time(far_past, 1) == {:error, :out_of_range}
    end

    test "round_at/2 answers for any time, on any chain with in-range timing" do
      earliest = %{Chains.quicknet() | genesis_time: -(2 ** 63), period: 1}
      latest = %{Chains.quicknet() | genesis_time: 2 ** 63 - 1, period: 2 ** 32 - 1}
      now = ~U[2026-01-01 00:00:00Z]

      assert Drand.round_at(earliest, now) == DateTime.to_unix(now) + 2 ** 63 + 1
      assert Drand.round_at(earliest, now) <= @max_round
      assert Drand.round_at(latest, now) == 0
      assert Drand.round_at(latest, ~U[9999-12-31 23:59:59Z]) == 0
    end

    test "round_at/2 and round_time/2 raise ArgumentError for chain info with out-of-range timing" do
      for chain <- [
            %{Chains.quicknet() | period: 0},
            %{Chains.quicknet() | period: 2 ** 32},
            %{Chains.quicknet() | genesis_time: 2 ** 63}
          ] do
        assert_raise ArgumentError, ~r/timing out of range/, fn ->
          Drand.round_at(chain, DateTime.utc_now())
        end

        assert_raise ArgumentError, ~r/timing out of range/, fn -> Drand.round_time(chain, 1) end
      end
    end
  end

  describe "over the default transport" do
    alias Drand.Test.HostileRelay

    # Each hostile relay answers on a real local socket; the last one serves a
    # genuine round, so the call must get past every one of them in time.
    test "fails over past relays that drip, flood, redirect, crash or lie" do
      round = JSON.encode!(quicknet_round())
      json = [{"content-type", "application/json"}]

      relays = [
        HostileRelay.start(fn socket, _request ->
          :gen_tcp.send(socket, HostileRelay.head(200, [{"content-length", "100000"}]))
          HostileRelay.drip(socket, :binary.copy(" ", 100_000), 50)
        end),
        HostileRelay.start(fn socket, _request ->
          :gen_tcp.send(socket, HostileRelay.head(200, [{"content-length", "1073741824"}]))
          HostileRelay.flood(socket, :binary.copy(" ", 65_536))
        end),
        HostileRelay.start(HostileRelay.respond(302, [{"location", "file:///etc/passwd"}], "")),
        HostileRelay.start(HostileRelay.respond(200, json, :zlib.gzip(round))),
        HostileRelay.start(HostileRelay.respond(200, json, "[" <> round <> "]")),
        HostileRelay.start(fn socket, _request -> :gen_tcp.close(socket) end),
        HostileRelay.start(HostileRelay.respond(200, json, round))
      ]

      client =
        Client.new!(chain: Chains.quicknet(), relays: relays, transport_opts: [timeout: 300])

      {micros, result} = :timer.tc(fn -> Drand.get(client, 1) end)
      assert {:ok, %Beacon{round: 1}} = result
      assert micros < 3_000_000
    end

    test "reports every hostile relay's failure, each one small" do
      relays = [
        HostileRelay.start(fn _socket, _request -> Process.sleep(:infinity) end),
        HostileRelay.start(HostileRelay.respond(200, [], :binary.copy("a", 70_000))),
        HostileRelay.start(
          HostileRelay.respond(301, [{"location", "https://elsewhere.example"}], "")
        ),
        HostileRelay.start(HostileRelay.respond(200, [], "{nope"))
      ]

      client =
        Client.new!(chain: Chains.quicknet(), relays: relays, transport_opts: [timeout: 200])

      assert {:error, {:all_relays_failed, failures}} = Drand.get(client, 1)

      assert [
               {:transport, %Req.TransportError{reason: :timeout}},
               :body_too_large,
               {:http_status, 301},
               :invalid_json
             ] == Enum.map(failures, &elem(&1, 1))

      assert :erlang.external_size(failures) < 2_000
    end

    test "leaves no message behind in a caller that traps exits" do
      Process.flag(:trap_exit, true)
      round = JSON.encode!(quicknet_round())

      relays = [
        HostileRelay.start(HostileRelay.respond(500, [], "")),
        HostileRelay.start(
          HostileRelay.respond(200, [{"content-type", "application/json"}], round)
        )
      ]

      client = Client.new!(chain: Chains.quicknet(), relays: relays)
      assert {:ok, %Beacon{round: 1}} = Drand.get(client, 1)
      refute_receive _, 100
    end
  end
end
