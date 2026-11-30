defmodule Drand.HTTPTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Drand.Test.HostileRelay, only: [respond: 3, send_response: 4, head: 2]

  alias Drand.HTTP
  alias Drand.Test.HostileRelay

  @json [{"content-type", "application/json"}]

  defp get(stub, opts \\ []) do
    Req.Test.stub(__MODULE__, stub)
    {req_options, opts} = Keyword.pop(opts, :req_options, [])
    req_options = Keyword.put(req_options, :plug, {Req.Test, __MODULE__})
    HTTP.get("https://relay.example/x", [req_options: req_options] ++ opts)
  end

  defp timed(fun) do
    {micros, result} = :timer.tc(fun)
    {div(micros, 1000), result}
  end

  describe "a well-behaved relay" do
    test "returns a JSON object body" do
      assert get(&Req.Test.json(&1, %{"round" => 1})) == {:ok, %{"round" => 1}}
    end

    test "parses a JSON body sent without a JSON content type" do
      assert get(&Plug.Conn.send_resp(&1, 200, ~s({"round":2}))) == {:ok, %{"round" => 2}}
    end

    test "works over a real socket" do
      url = HostileRelay.start(respond(200, @json, ~s({"round":3})))
      assert HTTP.get(url <> "/x", []) == {:ok, %{"round" => 3}}
    end

    test "reports a non-200 status" do
      assert get(&Plug.Conn.send_resp(&1, 500, "Failed to get beacon")) ==
               {:error, {:http_status, 500}}

      # Only 200 is decoded, even for another 2xx with a JSON body.
      assert get(&(&1 |> Plug.Conn.put_status(206) |> Req.Test.json(%{"round" => 1}))) ==
               {:error, {:http_status, 206}}
    end

    test "reports a worker that dies abnormally at once, not at the deadline" do
      {ms, result} =
        timed(fn ->
          get(fn conn ->
            Process.exit(self(), :boom)
            conn
          end)
        end)

      assert result == {:error, {:transport, {:exit, :boom}}}
      assert ms < 2_000
    end

    test "reports a transport failure" do
      assert {:error, {:transport, %Req.TransportError{reason: :econnrefused}}} =
               get(&Req.Test.transport_error(&1, :econnrefused))
    end
  end

  describe "a body that is not a JSON object" do
    test "is :invalid_json whatever the content type" do
      for body <- ["not json", "{nope", ~s({"round":1}x), <<"{\"a\":\"", 0xFF, "\"}">>, ""],
          type <- ["application/json", "text/plain"] do
        stub = fn conn ->
          conn |> Plug.Conn.put_resp_content_type(type) |> Plug.Conn.send_resp(200, body)
        end

        assert get(stub) == {:error, :invalid_json}, "#{inspect(body)} as #{type}"
      end
    end

    test "is :invalid_json for a JSON scalar or array" do
      for body <- ["1", "-2.5", ~s("str"), "null", "true", "[1,2]", "[]"] do
        assert get(&Plug.Conn.send_resp(&1, 200, body)) == {:error, :invalid_json}
      end

      assert get(&Req.Test.json(&1, [1, 2])) == {:error, :invalid_json}
    end

    test "is :invalid_json from a real socket with a JSON content type" do
      url = HostileRelay.start(respond(200, @json, "{nope"))
      assert HTTP.get(url <> "/x", []) == {:error, :invalid_json}
    end

    test "keeps no part of the body in the error" do
      body = String.duplicate("x", 1_000_000)

      stub = fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, body)
      end

      assert get(stub, max_body_bytes: 2_000_000) == {:error, :invalid_json}
    end
  end

  describe "the body cap" do
    test "refuses a body one byte over the default" do
      assert get(&Plug.Conn.send_resp(&1, 200, :binary.copy("a", 65_537))) ==
               {:error, :body_too_large}
    end

    test "accepts a body exactly at the default" do
      body = ~s({"r":") <> :binary.copy("a", 65_536 - 8) <> ~s("})
      assert byte_size(body) == 65_536
      assert {:ok, %{"r" => _}} = get(&Plug.Conn.send_resp(&1, 200, body))
    end

    test "is set by :max_body_bytes" do
      stub = &Req.Test.json(&1, %{"round" => 1})
      assert get(stub, max_body_bytes: 10) == {:error, :body_too_large}
      assert get(stub, max_body_bytes: 11) == {:ok, %{"round" => 1}}
    end

    test "cannot be turned off through req_options" do
      stub = &Plug.Conn.send_resp(&1, 200, :binary.copy("a", 70_000))
      req_options = [into: nil, raw: false, decode_body: true, compressed: true]
      assert get(stub, req_options: req_options) == {:error, :body_too_large}
    end

    test "stops a 1 GiB body with a content-length soon after the cap" do
      parent = self()

      url =
        HostileRelay.start(fn socket, _request ->
          :gen_tcp.send(socket, head(200, [{"content-length", "1073741824"} | @json]))
          send(parent, {:sent, HostileRelay.flood(socket, :binary.copy("a", 65_536))})
        end)

      assert {elapsed, {:error, :body_too_large}} = timed(fn -> HTTP.get(url <> "/x", []) end)
      assert elapsed < 2_000
      # What the relay got out before the client hung up: the cap plus what
      # the socket buffers held, nowhere near the gigabyte it offered.
      assert_receive {:sent, sent}, 2_000
      assert sent < 64 * 1_048_576
    end

    test "stops an endless chunked body after the cap" do
      url =
        HostileRelay.start(fn socket, _request ->
          :gen_tcp.send(socket, head(200, [{"transfer-encoding", "chunked"} | @json]))
          HostileRelay.flood(socket, ["10000\r\n", :binary.copy("a", 65_536), "\r\n"])
        end)

      assert {elapsed, {:error, :body_too_large}} = timed(fn -> HTTP.get(url <> "/x", []) end)
      assert elapsed < 2_000
    end

    test "does not read the body of an error status" do
      url =
        HostileRelay.start(fn socket, _request ->
          :gen_tcp.send(socket, head(500, [{"content-length", "1073741824"}]))
          HostileRelay.flood(socket, :binary.copy("a", 65_536))
        end)

      assert HTTP.get(url <> "/x", []) == {:error, {:http_status, 500}}
    end

    property "accepts a body at or under the cap and refuses one over it" do
      check all(max <- integer(1..2048), size <- integer(max(max - 64, 0)..(max + 64))) do
        body = :binary.copy("a", size)
        result = get(&Plug.Conn.send_resp(&1, 200, body), max_body_bytes: max)

        if size > max,
          do: assert(result == {:error, :body_too_large}),
          else: assert(result == {:error, :invalid_json})
      end
    end
  end

  describe "compressed bodies" do
    # A gzip body of about 10 KB that inflates to 10 MB.
    @bomb :zlib.gzip(:binary.copy(" ", 10_000_000))

    test "are never inflated, even when req_options ask for it" do
      parent = self()

      url =
        HostileRelay.start(fn socket, request ->
          send(parent, {:request, request})
          send_response(socket, 200, [{"content-encoding", "gzip"} | @json], @bomb)
        end)

      for req_options <- [[], [compressed: true], [compressed: true, raw: false]] do
        assert HTTP.get(url <> "/x", req_options: req_options) == {:error, :invalid_json}
        assert_received {:request, request}
        refute request =~ ~r/accept-encoding/i
      end
    end

    test "are never unpacked by content type" do
      url = HostileRelay.start(respond(200, [{"content-type", "application/gzip"}], @bomb))
      assert HTTP.get(url <> "/x", req_options: [decode_body: true]) == {:error, :invalid_json}
    end

    test "are refused by the cap before they could be inflated" do
      body = HostileRelay.gzip_spaces(100)
      assert byte_size(body) > 65_536
      url = HostileRelay.start(respond(200, [{"content-encoding", "gzip"}], body))
      assert HTTP.get(url <> "/x", req_options: [compressed: true]) == {:error, :body_too_large}
    end
  end

  describe "the deadline" do
    test "stops a relay that drips its body past it" do
      url =
        HostileRelay.start(fn socket, _request ->
          :gen_tcp.send(socket, head(200, [{"content-length", "100000"}]))
          HostileRelay.drip(socket, :binary.copy("a", 100_000), 50)
        end)

      opts = [timeout: 300, req_options: [receive_timeout: 1_000]]

      assert {elapsed, {:error, {:transport, %Req.TransportError{reason: :timeout}}}} =
               timed(fn -> HTTP.get(url <> "/x", opts) end)

      assert elapsed < 1_000
    end

    test "stops a relay that drips its status line and headers" do
      url =
        HostileRelay.start(fn socket, _request ->
          HostileRelay.drip(socket, IO.iodata_to_binary(head(200, @json)), 50)
        end)

      assert {elapsed, {:error, {:transport, %Req.TransportError{reason: :timeout}}}} =
               timed(fn -> HTTP.get(url <> "/x", timeout: 300) end)

      assert elapsed < 1_000
    end

    test "stops a relay that never answers, whatever req_options say" do
      url = HostileRelay.start(fn _socket, _request -> Process.sleep(:infinity) end)
      opts = [timeout: 300, req_options: [receive_timeout: 60_000, request_timeout: 60_000]]

      assert {elapsed, {:error, {:transport, %Req.TransportError{reason: :timeout}}}} =
               timed(fn -> HTTP.get(url <> "/x", opts) end)

      assert elapsed < 1_000
    end

    test "leaves no message or link behind, even in a caller trapping exits" do
      Process.flag(:trap_exit, true)
      silent = HostileRelay.start(fn _socket, _request -> Process.sleep(:infinity) end)
      ok = HostileRelay.start(respond(200, @json, ~s({"round":5})))
      {:ok, closed} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(closed)
      :gen_tcp.close(closed)
      {:links, links} = Process.info(self(), :links)

      assert {:error, {:transport, _}} = HTTP.get(silent <> "/x", timeout: 100)
      assert HTTP.get(ok <> "/x", []) == {:ok, %{"round" => 5}}
      assert HTTP.get(ok <> "/x", max_body_bytes: 1) == {:error, :body_too_large}

      assert {:error, {:transport, %Req.TransportError{reason: :econnrefused}}} =
               HTTP.get("http://127.0.0.1:#{port}/x", [])

      assert Process.info(self(), :links) == {:links, links}
      refute_receive _, 100
    end

    test "stops the request when its caller exits" do
      url = HostileRelay.start(fn _socket, _request -> Process.sleep(:infinity) end)
      caller = spawn(fn -> HTTP.get(url <> "/x", timeout: 60_000) end)
      guard = await_monitor(caller, [])
      worker = await_monitor(guard, [caller])
      guard_ref = Process.monitor(guard)
      worker_ref = Process.monitor(worker)

      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}, 1_000
      assert_receive {:DOWN, ^guard_ref, :process, ^guard, :normal}, 1_000
    end

    test "returns an error if the process enforcing it is killed" do
      url = HostileRelay.start(fn _socket, _request -> Process.sleep(:infinity) end)
      # The request must still be waiting when the guard is killed, however
      # loaded the machine, so neither bound may fire first.
      opts = [timeout: 60_000, req_options: [receive_timeout: 30_000]]
      task = Task.async(fn -> HTTP.get(url <> "/x", opts) end)
      guard = await_monitor(task.pid, [self()])

      Process.exit(guard, :kill)
      assert Task.await(task) == {:error, {:transport, {:exit, :killed}}}
    end
  end

  # Waits for `pid` to monitor a process other than those in `known`, and
  # returns it: how the tests find the processes a request runs in.
  defp await_monitor(pid, known) do
    {:monitors, monitors} = Process.info(pid, :monitors)

    case for({:process, monitored} <- monitors, monitored not in known, do: monitored) do
      [monitored | _] ->
        monitored

      [] ->
        Process.sleep(5)
        await_monitor(pid, known)
    end
  end

  describe "headers and interim responses" do
    # Finch keeps the headers of every 1xx response for the whole request,
    # and Mint's 256 KiB header limit restarts with each one, so only the
    # memory cap stops this.
    test "cannot fill memory with endless 1xx responses" do
      interim = ["HTTP/1.1 100 Continue\r\nx: ", :binary.copy("a", 200_000), "\r\n\r\n"]
      url = HostileRelay.start(fn socket, _request -> HostileRelay.flood(socket, interim) end)
      before = :erlang.memory(:total)
      sampler = Task.async(fn -> peak_memory(before) end)

      assert {elapsed, {:error, :response_too_large}} =
               timed(fn -> HTTP.get(url <> "/x", timeout: 5_000) end)

      send(sampler.pid, :stop)
      assert elapsed < 2_000
      assert Task.await(sampler) - before < 300 * 1_048_576
    end
  end

  defp peak_memory(peak) do
    receive do
      :stop -> peak
    after
      10 -> peak_memory(max(peak, :erlang.memory(:total)))
    end
  end

  describe "redirects" do
    test "are not followed: the relay fails with its status" do
      parent = self()

      elsewhere =
        HostileRelay.start(fn socket, _request ->
          send(parent, :elsewhere_called)
          send_response(socket, 200, @json, ~s({"round":1}))
        end)

      url = HostileRelay.start(respond(302, [{"location", elsewhere <> "/x"}], ""))
      assert HTTP.get(url <> "/x", []) == {:error, {:http_status, 302}}
      refute_received :elsewhere_called
    end

    test "with a malformed location are a failed relay, not a raise" do
      url = HostileRelay.start(respond(301, [{"location", "http://[::1"}], ""))
      assert HTTP.get(url <> "/x", []) == {:error, {:http_status, 301}}
    end

    test "can be opted into, and the target is still bounded" do
      target = HostileRelay.start(respond(200, @json, ~s({"round":4})))
      url = HostileRelay.start(respond(301, [{"location", target <> "/y"}], ""))
      opts = [req_options: [redirect: true, redirect_log_level: false]]
      assert HTTP.get(url <> "/x", opts) == {:ok, %{"round" => 4}}

      big = HostileRelay.start(respond(200, @json, :binary.copy("a", 70_000)))
      url = HostileRelay.start(respond(301, [{"location", big <> "/y"}], ""))
      assert HTTP.get(url <> "/x", opts) == {:error, :body_too_large}
    end

    test "opted into, to a URL Finch cannot request, are an error, not a raise" do
      url = HostileRelay.start(respond(302, [{"location", "file:///etc/passwd"}], ""))
      opts = [req_options: [redirect: true, redirect_log_level: false]]
      assert {:error, {:transport, %ArgumentError{}}} = HTTP.get(url <> "/x", opts)
    end
  end

  describe "what Req would raise, throw or exit" do
    test "is returned as a transport error" do
      assert {:error, {:transport, %ArgumentError{}}} = HTTP.get("ftp://relay.example/x", [])

      assert {:error, {:transport, %ArgumentError{}}} =
               get(&Req.Test.json(&1, %{}), req_options: [no_such_option: 1])

      assert get(fn _conn -> throw(:boom) end) == {:error, {:transport, {:throw, :boom}}}
      assert get(fn _conn -> exit(:boom) end) == {:error, {:transport, {:exit, :boom}}}
    end

    test "is bounded in size" do
      assert {:error, {:transport, {:truncated, description}}} =
               HTTP.get("ftp://relay.example/" <> String.duplicate("x", 5_000), [])

      assert description =~ "ArgumentError"
      assert byte_size(description) <= 1024
    end
  end

  test "refuses invalid options" do
    for {name, value} <- [max_body_bytes: 0, max_body_bytes: "1", timeout: -1, timeout: nil] do
      assert HTTP.get("https://relay.example/x", [{name, value}]) ==
               {:error, {:invalid_option, {name, value}}}
    end

    for value <- [:nope, [1], [{"authorization", "s3cret"}]] do
      assert HTTP.get("https://relay.example/x", req_options: value) ==
               {:error, {:invalid_option, :req_options}}
    end
  end

  defmodule CaptureAdapter do
    @moduledoc false
    # A Req adapter reporting the options a request was made with to the test
    # process, which started the task the request runs in.
    def run(request) do
      [test | _] = Process.get(:"$callers")
      send(test, {:options, request.options})
      {request, Req.Response.new(status: 200, body: "{}")}
    end
  end

  test "applies its defaults and lets req_options override them" do
    capture = CaptureAdapter

    assert HTTP.get("https://relay.example/x", req_options: [adapter: capture]) == {:ok, %{}}
    assert_received {:options, options}
    assert %{retry: false, redirect: false, receive_timeout: 5_000} = options
    refute Map.has_key?(options, :connect_options)

    req_options = [adapter: capture, retry: :transient, receive_timeout: 1, finch: :none]
    assert HTTP.get("https://relay.example/x", req_options: req_options) == {:ok, %{}}
    assert_received {:options, %{retry: :transient, receive_timeout: 1, finch: :none}}
  end
end
