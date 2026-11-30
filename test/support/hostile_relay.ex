defmodule Drand.Test.HostileRelay do
  @moduledoc false
  # A relay on a local TCP socket that answers every connection with a
  # handler, for what Req.Test's plug adapter cannot show because it never
  # goes through Finch: bytes sent slowly, real redirects, oversized and
  # compressed bodies on the wire.
  #
  # start/1 must be called from a test process: the acceptor is started with
  # start_supervised!/2, so ExUnit stops it, and every connection handler
  # linked to it, when the test ends. The listening socket belongs to the test
  # process and closes when it exits. No OS process is involved.

  import ExUnit.Callbacks, only: [start_supervised!: 2]

  @doc """
  Starts a relay and returns its base URL. `handler` gets the accepted socket
  and the request head, and writes whatever response it likes.
  """
  def start(handler) when is_function(handler, 2) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    start_supervised!({Task, fn -> accept(listen, handler) end}, id: make_ref())
    "http://127.0.0.1:#{port}"
  end

  @doc "A handler sending one complete response."
  def respond(status, headers, body) do
    fn socket, _request -> send_response(socket, status, headers, body) end
  end

  @doc """
  Writes a complete response with a content-length. Each connection serves
  one request, so the response says `connection: close`; without it the
  client may reuse a connection the relay is closing.
  """
  def send_response(socket, status, headers, body) do
    length = {"content-length", Integer.to_string(byte_size(body))}
    head = head(status, [length, {"connection", "close"} | headers])
    :gen_tcp.send(socket, [head, body])
  end

  @doc "Writes a status line and headers only."
  def head(status, headers) do
    [
      "HTTP/1.1 #{status} Status\r\n",
      Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end),
      "\r\n"
    ]
  end

  @doc "Sends `chunk` until the client hangs up, and returns the bytes sent."
  def flood(socket, chunk, sent \\ 0) do
    case :gen_tcp.send(socket, chunk) do
      :ok -> flood(socket, chunk, sent + IO.iodata_length(chunk))
      {:error, _} -> sent
    end
  end

  @doc "Gzip of `megabytes` MiB of spaces, built without holding them in memory."
  def gzip_spaces(megabytes) do
    z = :zlib.open()
    :ok = :zlib.deflateInit(z, :default, :deflated, 31, 8, :default)
    chunk = :binary.copy(" ", 1_048_576)
    body = for _ <- 1..megabytes, into: [], do: :zlib.deflate(z, chunk)
    body = IO.iodata_to_binary([body, :zlib.deflate(z, [], :finish)])
    :zlib.close(z)
    body
  end

  @doc """
  Sends `data` one byte at a time, `interval` ms apart, and stops early if
  the client hangs up (as it does at its deadline).
  """
  def drip(socket, <<byte, rest::binary>>, interval) do
    Process.sleep(interval)

    case :gen_tcp.send(socket, <<byte>>) do
      :ok -> drip(socket, rest, interval)
      {:error, _closed} -> :ok
    end
  end

  def drip(_socket, <<>>, _interval), do: :ok

  defp accept(listen, handler) do
    {:ok, socket} = :gen_tcp.accept(listen)
    pid = spawn_link(fn -> serve(socket, handler) end)
    :ok = :gen_tcp.controlling_process(socket, pid)
    accept(listen, handler)
  end

  defp serve(socket, handler) do
    case read_head(socket, "") do
      {:ok, request} -> handler.(socket, request)
      :error -> :ok
    end
  end

  defp read_head(socket, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :gen_tcp.recv(socket, 0, 5_000) do
        {:ok, data} -> read_head(socket, acc <> data)
        {:error, _} -> :error
      end
    end
  end
end
