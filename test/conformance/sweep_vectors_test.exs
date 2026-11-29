defmodule Drand.Conformance.SweepVectorsTest do
  # Rounds and chain info from the 2026-11-29 sweep of every public relay
  # (see test/vectors/SOURCE.md): every chain the relays serve, in both API
  # versions' shapes, each round byte-identical across the relays that served
  # it. Also the relays' real answers to edge-case requests.
  use ExUnit.Case, async: true

  import Drand.Test.Fixtures, only: [info_map: 1]

  alias Drand.{Beacon, ChainInfo, Client, HTTP, Verify}
  alias Drand.Test.Fixtures.StubTransport
  alias Drand.Test.Vectors

  @captured_by ~U[2026-11-29 23:59:59Z]
  @required_rounds [1, 2, 3, 1000, 1_000_000]
  @unsupported "bls-bn254-unchained-on-g1"

  defp parse!(raw) do
    {:ok, beacon} = Beacon.from_map(raw)
    beacon
  end

  test "the sweep covers every chain the public relays serve" do
    assert Enum.map(Vectors.sweep(), &elem(&1, 0)) == [
             "mainnet-default",
             "mainnet-evmnet",
             "mainnet-quicknet",
             "testnet-default",
             "testnet-evmnet-t",
             "testnet-quicknet-t"
           ]
  end

  for {name, doc} <- Vectors.sweep(), Vectors.pinned(name) != nil do
    @name name
    @doc_ doc

    describe name do
      setup do
        %{info: Vectors.pinned(@name), rounds: @doc_["rounds"]}
      end

      test "v1 and v2 chain info parse to the pinned chain", %{info: info} do
        assert ChainInfo.from_map(@doc_["info"]["v1"]) == {:ok, info}
        assert ChainInfo.from_map(@doc_["info"]["v2"]) == {:ok, info}
        assert ChainInfo.to_map(info) == @doc_["info"]["v2"]
        assert ChainInfo.hex_hash(info) == @doc_["chain_hash"]
      end

      test "every round parses the same from both shapes and verifies", %{info: info} = ctx do
        for raw <- ctx.rounds do
          from_v1 = parse!(raw["v1"])
          assert parse!(raw["v2"]) == from_v1
          assert from_v1.round == raw["round"]
          assert Base.encode16(from_v1.randomness, case: :lower) == raw["v1"]["randomness"]
          assert Beacon.to_map(from_v1) == raw["v1"]
          assert Verify.verify(info, from_v1) == :ok, "round #{raw["round"]}"
        end
      end

      test "covers the early rounds, a million, random historic rounds and a run", ctx do
        rounds = Enum.map(ctx.rounds, & &1["round"])
        assert rounds == Enum.sort(Enum.uniq(rounds))
        assert @required_rounds -- rounds == []
        assert length(rounds) >= 19

        # Every round existed when it was captured.
        for round <- rounds, do: assert(Drand.round_at(ctx.info, @captured_by) >= round)
      end

      test "the consecutive run and rounds 1 to 3 verify as chains, and link",
           %{info: info} = ctx do
        start = @doc_["consecutive_run_start"]
        beacons = Enum.map(ctx.rounds, &parse!(&1["v1"]))
        run = Enum.filter(beacons, &(&1.round in start..(start + 9)))
        assert Enum.map(run, & &1.round) == Enum.to_list(start..(start + 9))
        assert Verify.verify_chain(info, run) == :ok
        assert Verify.verify_chain(info, Enum.take(beacons, 3)) == :ok
        assert Verify.verify_chain(info, beacons) == :ok

        if info.scheme == "pedersen-bls-chained" do
          [first | _] = beacons
          assert first.previous_signature == info.genesis_seed

          for [a, b] <- Enum.chunk_every(run, 2, 1, :discard),
              do: assert(b.previous_signature == a.signature)

          # A run out of order, or with a link broken, is refused.
          [a, b | _] = run
          assert Verify.verify_chain(info, [b, a]) == {:error, {a.round, :out_of_order}}

          assert Verify.verify_chain(info, [a, %{b | previous_signature: first.signature}]) ==
                   {:error, {b.round, :broken_chain}}
        else
          assert Enum.all?(beacons, &is_nil(&1.previous_signature))
        end
      end

      test "every round was served identically over both API versions by several relays", ctx do
        for raw <- ctx.rounds do
          apis =
            raw["sources"] |> Enum.map(&(&1 |> String.split(" ") |> List.last())) |> Enum.uniq()

          assert Enum.sort(apis) == ["v1", "v2"]
          assert length(raw["sources"]) >= 5
        end
      end

      test "agrees with the earlier capture of the same chain", ctx do
        earlier = Map.new(Vectors.live(@name)["beacons"], &{&1["round"], parse!(&1)})
        common = for raw <- ctx.rounds, Map.has_key?(earlier, raw["round"]), do: raw
        assert length(common) >= 4

        for raw <- common, do: assert(parse!(raw["v1"]) == earlier[raw["round"]])
      end
    end
  end

  for {name, doc} <- Vectors.sweep(), Vectors.pinned(name) == nil do
    @doc_ doc

    describe "#{name} (unsupported scheme)" do
      test "its chain info parses in both shapes, and its timing is usable" do
        assert {:ok, %ChainInfo{scheme: @unsupported} = info} =
                 ChainInfo.from_map(@doc_["info"]["v1"])

        assert ChainInfo.from_map(@doc_["info"]["v2"]) == {:ok, info}
        assert ChainInfo.hex_hash(info) == @doc_["chain_hash"]
        assert Drand.round_at(info, @captured_by) > 1_000_000
        assert {:ok, _} = Drand.round_time(info, 1)
      end

      test "its rounds parse but cannot be verified" do
        {:ok, info} = ChainInfo.from_map(@doc_["info"]["v2"])

        for raw <- @doc_["rounds"] do
          beacon = parse!(raw["v1"])
          assert parse!(raw["v2"]) == beacon
          assert Verify.verify(info, beacon) == {:error, {:unsupported_scheme, @unsupported}}
        end
      end

      test "a client for it is refused, from pinned info or from the relays" do
        {:ok, info} = ChainInfo.from_map(@doc_["info"]["v2"])
        assert Client.new(chain: info) == {:error, {:unsupported_scheme, @unsupported}}

        respond = fn
          "https://v2.example" <> _ -> {:ok, @doc_["info"]["v2"]}
          "https://v1.example" <> _ -> {:ok, @doc_["info"]["v1"]}
        end

        assert Client.new(
                 chain_hash: @doc_["chain_hash"],
                 relays: ["https://v2.example", {"https://v1.example", :v1}],
                 transport: StubTransport,
                 transport_opts: [respond: respond]
               ) == {:error, {:unsupported_scheme, @unsupported}}
      end
    end
  end

  test "no swept round verifies against another chain" do
    for {name, doc} <- Vectors.sweep(),
        {other, _} <- Vectors.sweep(),
        info <- [Vectors.pinned(other)],
        info != nil,
        other != name do
      beacon = doc["rounds"] |> List.last() |> Map.fetch!("v1") |> parse!()
      assert {:error, _} = Verify.verify(info, beacon), "#{name} verified as #{other}"
    end
  end

  describe "the relays' answers to edge-case requests" do
    setup do
      %{cases: Vectors.edge_responses()}
    end

    defp serve(%{"status" => status, "content_type" => type, "body" => body}) do
      Req.Test.stub(__MODULE__, fn conn ->
        conn |> Plug.Conn.put_resp_content_type(type, nil) |> Plug.Conn.send_resp(status, body)
      end)

      HTTP.get("https://relay.example/x", req_options: [plug: {Req.Test, __MODULE__}])
    end

    test "cover every relay kind and the cases the library refuses locally", %{cases: cases} do
      assert cases |> Enum.map(& &1["relay"]) |> Enum.uniq() |> length() >= 3

      for kind <- ~w(round_0 neg_1 u64_max u64_max_plus_1 latest_plus_1000 nonexistent_chain) do
        assert Enum.any?(cases, &(&1["case"] == kind)), kind
      end
    end

    test "an error status is reported as such, whatever its body", %{cases: cases} do
      for c <- cases, c["status"] != 200 do
        assert serve(c) == {:error, {:http_status, c["status"]}}, "#{c["relay"]} #{c["case"]}"
      end
    end

    test "every 200 body is a JSON object, and every round in one verifies", %{cases: cases} do
      chains = [Drand.Chains.quicknet(), Drand.Chains.testnet_quicknet()]

      for c <- cases, c["status"] == 200 do
        assert {:ok, body} = serve(c), "#{c["relay"]} #{c["case"]}"

        case Beacon.from_map(body) do
          {:ok, beacon} ->
            assert Enum.any?(chains, &(Verify.verify(&1, beacon) == :ok)), c["case"]

          {:error, _} ->
            # Only /health answers with something other than a round.
            assert c["case"] == "health"
            assert {:error, _} = ChainInfo.from_map(body)
        end
      end
    end

    test "a round 0 answer is the latest round, which is why get/3 refuses round 0 locally",
         %{cases: cases} do
      for c <- cases, c["case"] == "round_0" do
        {:ok, body} = serve(c)
        assert body["round"] > 1_000_000
      end

      client =
        Client.new!(
          chain: Drand.Chains.quicknet(),
          transport: StubTransport,
          transport_opts: [respond: fn _ -> flunk("requested") end]
        )

      assert Drand.get(client, 0) == {:error, {:invalid_round, 0}}
    end
  end

  test "SHA256SUMS lists every vector file, and every file matches it" do
    root = Path.expand("../vectors", __DIR__)

    sums =
      root
      |> Path.join("SHA256SUMS")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Map.new(fn line ->
        [sum, path] = String.split(line, "  ", parts: 2)
        {path, sum}
      end)

    files =
      root |> Path.join("*/*.json") |> Path.wildcard() |> Enum.map(&Path.relative_to(&1, root))

    assert Enum.sort(Map.keys(sums)) == Enum.sort(files)

    for {path, sum} <- sums do
      digest = :crypto.hash(:sha256, File.read!(Path.join(root, path)))
      assert Base.encode16(digest, case: :lower) == sum, path
    end
  end

  test "pinned info encodes to exactly what the v2 relays serve" do
    for {name, doc} <- Vectors.sweep(), info <- [Vectors.pinned(name)], info != nil do
      assert info_map(info) == doc["info"]["v2"]
    end
  end
end
