defmodule Drand.Bench.LocalRelay do
  @moduledoc false
  # A drand relay on a local TCP socket, for the benchmarks and the burn-in.
  # Requests go through the real Drand.HTTP stack (Req, Finch, Mint, sockets)
  # without touching a public relay, which must never be load-tested.
  #
  # The first path segment picks how the relay behaves, so one server stands
  # in for any number of relays: "http://127.0.0.1:<port>/ok" serves rounds,
  # "http://127.0.0.1:<port>/hang" never answers, and so on (see modes/0).
  # Connections are HTTP/1.1 keep-alive, as the public relays are.
  #
  # Every process the relay starts is recorded in an ETS table, so the
  # burn-in can tell the relay's processes and sockets apart from the
  # library's, and stop/1 can end them all by PID.

  @modes ~w(ok badsig badjson e500 big slow hang close interim)

  @doc "The behaviours a relay URL's first path segment can select."
  def modes, do: @modes

  @doc """
  Starts a relay serving `rounds`, a map of `{chain_hash_hex, round}` to a
  round's JSON map. Returns a handle for url/2, owned_by_relay?/2 and stop/1.
  """
  def start(rounds) when is_map(rounds) do
    table = :ets.new(:drand_bench_relay, [:set, :public, write_concurrency: true])
    bodies = Map.new(rounds, fn {key, map} -> {key, JSON.encode!(map)} end)
    # Each round's body served under the next round's number: well formed,
    # but the signature is over another message, so verification fails only
    # after a full pairing check, the most a hostile relay can make it cost.
    wrong = bodies |> Map.keys() |> wrong_bodies(bodies)

    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :http_bin,
        active: false,
        reuseaddr: true,
        backlog: 4096,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listen)
    state = %{table: table, bodies: bodies, wrong: wrong}
    acceptor = spawn(fn -> accept(listen, state) end)
    :ok = :gen_tcp.controlling_process(listen, acceptor)
    :ets.insert(table, {acceptor, :acceptor})
    %{port: port, table: table, acceptor: acceptor, listen: listen}
  end

  @doc "The base URL of a relay with the given behaviour."
  def url(%{port: port}, mode) when mode in @modes, do: "http://127.0.0.1:#{port}/#{mode}"

  @doc "A base URL on which nothing listens: every request is refused."
  def refused_url do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    "http://127.0.0.1:#{port}/refused"
  end

  @doc "Whether a process belongs to the relay."
  def owned_by_relay?(%{table: table}, pid), do: :ets.member(table, pid)

  @doc "How many processes the relay is running."
  def process_count(%{table: table}), do: :ets.info(table, :size)

  @doc "Stops the relay and every process it started."
  def stop(%{table: table, listen: listen}) do
    :gen_tcp.close(listen)

    for {pid, _} <- :ets.tab2list(table) do
      Process.exit(pid, :kill)
    end

    :ets.delete(table)
    :ok
  end

  defp wrong_bodies(keys, bodies) do
    keys
    |> Enum.sort()
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.filter(fn [{h1, _}, {h2, _}] -> h1 == h2 end)
    |> Map.new(fn [{hash, a}, {hash, b}] ->
      {{hash, a}, String.replace(bodies[{hash, b}], ~s("round":#{b}), ~s("round":#{a}))}
    end)
  end

  defp accept(listen, state) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        handler = spawn(fn -> receive(do: (:go -> serve(socket, state))) end)
        :ets.insert(state.table, {handler, :handler})

        case :gen_tcp.controlling_process(socket, handler) do
          :ok -> send(handler, :go)
          {:error, _} -> Process.exit(handler, :kill)
        end

        accept(listen, state)

      {:error, _closed} ->
        :ok
    end
  end

  defp serve(socket, state) do
    result =
      case read_request(socket) do
        {:ok, path} -> respond(socket, String.split(path, "/", trim: true), state)
        :error -> :close
      end

    case result do
      :keep_alive ->
        serve(socket, state)

      :close ->
        :gen_tcp.close(socket)
        :ets.delete(state.table, self())
    end
  end

  defp read_request(socket) do
    case :gen_tcp.recv(socket, 0, 60_000) do
      {:ok, {:http_request, :GET, {:abs_path, path}, _version}} -> skip_headers(socket, path)
      _ -> :error
    end
  end

  defp skip_headers(socket, path) do
    case :gen_tcp.recv(socket, 0, 60_000) do
      {:ok, :http_eoh} -> {:ok, path}
      {:ok, {:http_header, _, _, _, _}} -> skip_headers(socket, path)
      _ -> :error
    end
  end

  # v2: /<mode>/v2/chains/<hash>/rounds/<n>; v1: /<mode>/<hash>/public/<n>
  defp respond(socket, [mode | rest], state) do
    key =
      case rest do
        ["v2", "chains", hash, "rounds", n] -> {hash, parse_round(n)}
        [hash, "public", n] -> {hash, parse_round(n)}
        _ -> :unknown
      end

    behave(mode, socket, key, state)
  end

  defp respond(socket, [], _state), do: reply(socket, 404, "{}")

  defp parse_round(n) do
    case Integer.parse(n) do
      {round, ""} -> round
      _ -> n
    end
  end

  defp behave("ok", socket, key, state) do
    case state.bodies do
      %{^key => body} -> reply(socket, 200, body)
      _ -> reply(socket, 404, ~s({"error":"not found"}))
    end
  end

  defp behave("badsig", socket, key, state) do
    case state.wrong do
      %{^key => body} -> reply(socket, 200, body)
      _ -> reply(socket, 404, ~s({"error":"not found"}))
    end
  end

  defp behave("badjson", socket, _key, _state),
    do: reply(socket, 200, "<html>captive portal</html>")

  defp behave("e500", socket, _key, _state), do: reply(socket, 500, ~s({"error":"internal"}))

  # A body far over the client's cap, sent until the client hangs up.
  defp behave("big", socket, _key, _state) do
    :gen_tcp.send(socket, head(200, [{"content-length", "1073741824"}]))
    flood(socket, :binary.copy("7", 65_536))
  end

  # A byte every 100 ms: each read succeeds, so only a whole-request deadline
  # stops it.
  defp behave("slow", socket, _key, _state) do
    :gen_tcp.send(socket, head(200, [{"content-length", "1048576"}]))
    drip(socket)
  end

  # Never answers. The read returns as soon as the client hangs up, so the
  # handler ends with the client's request.
  defp behave("hang", socket, _key, _state) do
    _ = :gen_tcp.recv(socket, 0, 60_000)
    :close
  end

  defp behave("close", _socket, _key, _state), do: :close

  # Endless interim responses with large headers, which no body cap sees.
  defp behave("interim", socket, _key, _state) do
    filler = :binary.copy("x", 4_000)
    headers = for i <- 1..16, do: {"x-filler-#{i}", filler}
    flood(socket, head(103, headers))
  end

  defp behave(_mode, socket, _key, _state), do: reply(socket, 404, "{}")

  defp reply(socket, status, body) do
    headers = [
      {"content-type", "application/json"},
      {"content-length", Integer.to_string(byte_size(body))}
    ]

    case :gen_tcp.send(socket, [head(status, headers), body]) do
      :ok -> :keep_alive
      {:error, _} -> :close
    end
  end

  defp head(status, headers) do
    [
      "HTTP/1.1 #{status} Status\r\n",
      Enum.map(headers, fn {k, v} -> [k, ": ", v, "\r\n"] end),
      "\r\n"
    ]
  end

  defp flood(socket, chunk) do
    case :gen_tcp.send(socket, chunk) do
      :ok -> flood(socket, chunk)
      {:error, _} -> :close
    end
  end

  defp drip(socket) do
    case :gen_tcp.send(socket, "7") do
      :ok ->
        Process.sleep(100)
        drip(socket)

      {:error, _} ->
        :close
    end
  end
end
