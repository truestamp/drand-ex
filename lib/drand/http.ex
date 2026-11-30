defmodule Drand.HTTP do
  @moduledoc """
  The default `Drand.Transport`, over `Req`.

  A relay is untrusted: every body it serves is checked against the pinned
  chain, but it can still send any bytes at any pace. So each request is
  bounded, whatever the relay does:

  - **Size.** The body is read as it arrives and the request stops once it
    passes `:max_body_bytes` (default 65_536; real relay bodies are under
    1 KiB), returning `{:error, :body_too_large}`. Bodies are never
    decompressed: no `accept-encoding` is sent and a `content-encoding` is not
    undone, so a small compressed body cannot expand in memory. Headers and
    interim (1xx) responses are bounded too: the request runs in a process
    whose memory, binaries included, is capped at four times
    `:max_body_bytes` plus 32 MiB (a TLS request needs about 3 MiB). A relay
    that passes the cap, for example with an endless stream of 1xx responses
    with large headers, stops the request at once with
    `{:error, :response_too_large}`.
  - **Time.** The whole request, from DNS and connecting to the last body
    byte, must finish within `:timeout` milliseconds (default 10_000), or it
    is stopped and returns
    `{:error, {:transport, %Req.TransportError{reason: :timeout}}}`. A relay
    that sends one byte at a time cannot hold the call open. The request runs
    in a short-lived process so that this bound holds even where `Req` and
    `Finch` have none, such as DNS resolution. That process is not linked to
    the caller, so a caller that traps exits gets no exit message from it,
    and it is stopped if the caller exits first.
  - **Redirects.** Not followed: a relay answering 3xx counts as failed and
    returns `{:error, {:http_status, status}}`, and the client moves on to the
    next relay. None of the public relays redirects over https. To follow
    them anyway (`http://drand.cloudflare.com` redirects to https), pass
    `req_options: [redirect: true, max_redirects: 2]`; size and time stay
    bounded across the redirects.
  - **Errors.** Error terms never hold the body. Only these are returned:
    `{:http_status, status}` (any status but 200), `:body_too_large`,
    `:response_too_large`, `:invalid_json` (a 200 body that is not a JSON
    object), `{:transport, exception}`,
    `{:invalid_option, {name, value}}` for a bad `:max_body_bytes` or
    `:timeout`, and `{:invalid_option, :req_options}` when `:req_options` is
    not a keyword list. An exception raised inside `Req`,
    such as for a bad option or a URL it cannot request, is returned as
    `{:transport, exception}` rather than raised.

  ## Options

  Pass these as the client's `:transport_opts`:

  - `:max_body_bytes` - the largest body accepted, in bytes (default 65_536)
  - `:timeout` - the most milliseconds one request may take (default 10_000)
  - `:req_options` - extra `Req` options, merged over the defaults
    `retry: false` (failover to the next relay is the retry),
    `redirect: false` and `receive_timeout: 5_000`. The connect timeout is
    Finch's default of 5 seconds.

  Some `Req` options are always overridden, because they would undo the
  bounds above: `:into`, `:raw`, `:compressed` and `:decode_body`. The body
  is always decoded here, with `JSON`, so `Req`'s `:decoders` have no effect.
  `:finch` and `:connect_options` cannot be combined (a `Req` rule). Passing
  `connect_options: [transport_opts: [verify: :verify_none]]` turns off TLS
  certificate checks; rounds are still verified, so this costs only privacy.
  """

  @behaviour Drand.Transport

  @max_body_bytes 65_536
  @timeout 10_000
  @defaults [retry: false, redirect: false, receive_timeout: 5_000]
  @heap_margin 32 * 1_048_576

  @doc """
  GETs `url` and returns its body decoded as a JSON object.

  See the moduledoc for `opts` and the errors.
  """
  @impl Drand.Transport
  @spec get(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get(url, opts) do
    with {:ok, max} <- option(opts, :max_body_bytes, @max_body_bytes),
         {:ok, timeout} <- option(opts, :timeout, @timeout),
         {:ok, req_options} <- req_options(opts, max) do
      within(timeout, max, fn -> request(url, req_options) end)
    end
  end

  defp option(opts, name, default) do
    case Keyword.get(opts, name, default) do
      value when is_integer(value) and value > 0 -> {:ok, value}
      value -> {:error, {:invalid_option, {name, value}}}
    end
  end

  # The caller's options are merged over the defaults, then the options that
  # bound the body are forced, so no caller option can turn them off.
  defp req_options(opts, max) do
    user = Keyword.get(opts, :req_options, [])

    if Keyword.keyword?(user) do
      {:ok,
       @defaults
       |> Keyword.merge(user)
       |> Keyword.merge(into: collect(max), raw: true, compressed: false, decode_body: false)}
    else
      # Not echoed: it may hold credentials.
      {:error, {:invalid_option, :req_options}}
    end
  end

  # Runs the request in a worker process with a capped heap, watched by a
  # guard process that enforces the deadline. Neither is linked to the
  # caller, so a caller that traps exits gets no exit message from them, and
  # the worker can be killed for its memory without taking the caller along.
  # The guard monitors the caller and kills the worker if the caller exits
  # first. The request never raises (see request/2), so the worker always
  # replies, is killed for its memory, or is killed at the deadline. Killing
  # it closes its socket, which the worker owns.
  defp within(timeout, max, fun) do
    caller = self()
    tag = make_ref()
    callers = [caller | Process.get(:"$callers", [])]
    {guard, ref} = spawn_monitor(fn -> guard(caller, callers, tag, timeout, max, fun) end)

    receive do
      {^tag, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, ^guard, reason} ->
        {:error, {:transport, Drand.Transport.bound({:exit, reason})}}
    end
  end

  defp guard(caller, callers, tag, timeout, max, fun) do
    caller_ref = Process.monitor(caller)
    guard = self()

    # `$callers` lets Req.Test and similar tools find the caller's stubs, as
    # they would from a Task.
    {worker, worker_ref} =
      Process.spawn(
        fn ->
          Process.put(:"$callers", callers)
          send(guard, {tag, fun.()})
        end,
        [:monitor, max_heap_size: max_heap(max)]
      )

    receive do
      {^tag, result} ->
        send(caller, {tag, result})

      {:DOWN, ^worker_ref, :process, ^worker, :killed} ->
        send(caller, {tag, {:error, :response_too_large}})

      # Any other death of the worker, such as an exit signal from a linked
      # port, is reported at once rather than after the deadline.
      {:DOWN, ^worker_ref, :process, ^worker, reason} ->
        send(caller, {tag, {:error, {:transport, Drand.Transport.bound({:exit, reason})}}})

      {:DOWN, ^caller_ref, :process, ^caller, _reason} ->
        Process.exit(worker, :kill)
    after
      timeout ->
        Process.exit(worker, :kill)
        send(caller, {tag, {:error, {:transport, %Req.TransportError{reason: :timeout}}}})
    end
  end

  # The most memory the worker may hold, binaries included, before it is
  # killed: room for the body a few times over while it is collected, plus a
  # fixed margin for Req, Finch, Mint and TLS. Response headers are not
  # covered by :max_body_bytes, and Finch keeps those of every interim (1xx)
  # response, so this is what bounds them.
  defp max_heap(max) do
    %{
      size: div(4 * max + @heap_margin, :erlang.system_info(:wordsize)),
      kill: true,
      error_logger: false,
      include_shared_binaries: true
    }
  end

  defp request(url, req_options) do
    url |> Req.get(req_options) |> result()
  rescue
    # Req raises rather than returns for a bad option or a URL Finch cannot
    # request, such as an opted-in redirect to file://. A relay must only be
    # able to fail its own request.
    exception -> {:error, {:transport, Drand.Transport.bound(exception)}}
  catch
    kind, value -> {:error, {:transport, Drand.Transport.bound({kind, value})}}
  end

  defp result({:ok, %Req.Response{private: %{drand_body_too_large: true}}}),
    do: {:error, :body_too_large}

  defp result({:ok, %Req.Response{status: 200, body: body}}), do: decode(body)
  defp result({:ok, %Req.Response{status: status}}), do: {:error, {:http_status, status}}
  defp result({:error, exception}), do: {:error, {:transport, Drand.Transport.bound(exception)}}

  # Collects a 200 body as it arrives and stops reading once it passes `max`.
  # Any other status is an error whatever its body says, so reading stops at
  # its first chunk.
  defp collect(max) do
    fn
      {:data, _data}, {request, %Req.Response{status: status} = response} when status != 200 ->
        {:halt, {request, %{response | body: ""}}}

      {:data, data}, {request, response} ->
        body = response.body <> data

        if byte_size(body) > max do
          response = Req.Response.put_private(response, :drand_body_too_large, true)
          {:halt, {request, %{response | body: ""}}}
        else
          {:cont, {request, %{response | body: body}}}
        end
    end
  end

  defp decode(body) do
    case JSON.decode(body) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, :invalid_json}
    end
  end
end
