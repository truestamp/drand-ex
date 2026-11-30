defmodule Drand.Client do
  @moduledoc """
  A configured client: one chain, the relays to read it from, and the
  transport to reach them.

  A client is a plain struct, built once and passed to `Drand.get/2`,
  `Drand.latest/2` and the rest. It holds no process or connection.

  ## Root of trust

  Every round is verified against the client's chain info, so `new/1` needs
  one of:

  - `:chain` - a `Drand.ChainInfo`, typically pinned in code (see
    `Drand.Chains`). No request is made.
  - `:chain_hash` - a chain hash pinned in code (32 bytes or 64 hex
    characters). For one of the chains in `Drand.Chains`, `new/1` uses that
    pinned info and makes no request. For any other chain it fetches the
    chain info from the relays and accepts it only if it hashes to this
    value.

  The chain hash does not cover the chain's scheme, so for a chain that is not
  in `Drand.Chains` a relay could name another scheme of the same group; that
  stops rounds verifying but cannot make a forged round verify. Pin the whole
  chain info with `:chain` where that matters.

  Either way, the chain's scheme must be one this library verifies (see
  `Drand.Scheme`); `new/1` returns `{:error, {:unsupported_scheme, id}}` for
  any other, such as `evmnet`'s.
  """

  alias Drand.{ChainInfo, Chains, Codec, Relay, Scheme, Transport}

  # :transport_opts is where credentials go (an authorization header, a proxy
  # password, a custom transport's API key), so it is never printed: not by
  # inspect/2, and so not in logs or crash reports that show a client. The
  # Inspect implementation is at the end of this file (not @derive with
  # :except: on Elixir 1.20 with OTP 27, cover cannot instrument the derived
  # module).
  @enforce_keys [:chain, :relays]
  defstruct [:chain, :relays, transport: Drand.HTTP, transport_opts: []]

  @type t :: %__MODULE__{
          chain: ChainInfo.t(),
          relays: [Relay.t(), ...],
          transport: module(),
          transport_opts: keyword()
        }

  @type option ::
          {:chain, ChainInfo.t()}
          | {:chain_hash, binary()}
          | {:relays, [Relay.spec(), ...]}
          | {:transport, module()}
          | {:transport_opts, keyword()}

  @doc """
  Builds a client.

  ## Options

  - `:chain` or `:chain_hash` - the root of trust (one is required; see above)
  - `:relays` - relays to try, in order: URLs, `{url, :v1 | :v2}` tuples or
    `Drand.Relay` structs. Defaults to `Drand.Chains.mainnet_relays/0`.
  - `:transport` - a `Drand.Transport` module (default `Drand.HTTP`)
  - `:transport_opts` - passed to every transport call, such as
    `[timeout: 5_000, req_options: [receive_timeout: 2_000]]` for
    `Drand.HTTP`. They may hold credentials, so `inspect/2` leaves them out.

  ## Examples

      {:ok, client} = Drand.Client.new(chain: Drand.Chains.quicknet())

      {:ok, client} =
        Drand.Client.new(
          chain_hash: "52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971"
        )
  """
  @spec new([option()]) :: {:ok, t()} | {:error, term()}
  def new(opts) when is_list(opts) do
    with {:ok, relays} <- relays(Keyword.get(opts, :relays, Chains.mainnet_relays())),
         {:ok, transport} <- transport(Keyword.get(opts, :transport, Drand.HTTP)),
         client = %__MODULE__{
           chain: nil,
           relays: relays,
           transport: transport,
           transport_opts: Keyword.get(opts, :transport_opts, [])
         },
         {:ok, chain} <- chain(client, opts) do
      {:ok, %{client | chain: chain}}
    end
  end

  @doc "Like `new/1`, but raises `ArgumentError` on error."
  @spec new!([option()]) :: t()
  def new!(opts) do
    case new(opts) do
      {:ok, client} -> client
      {:error, reason} -> raise ArgumentError, "invalid drand client: #{inspect(reason)}"
    end
  end

  @doc false
  # Calls the transport for each relay in order until `fun` accepts a body.
  # Returns the first `{:ok, value}`, or every relay's error. Takes any client
  # struct, including the one new/1 uses before it has chain info.
  #
  # Whatever the transport or `fun` does, it fails only the relay at hand: a
  # raise, throw or exit, or a result outside the transport contract, becomes
  # that relay's error and the next relay is tried. Each relay's reason is
  # bounded in size, since the list ends up in logs and Watcher messages.
  @spec first_ok(
          %__MODULE__{},
          (Relay.t() -> String.t()),
          (map() -> {:ok, term()} | {:error, term()})
        ) ::
          {:ok, term()} | {:error, {:all_relays_failed, [{String.t(), term()}]}}
  def first_ok(%__MODULE__{} = client, url_fun, fun) do
    client.relays
    |> Enum.reduce_while([], fn relay, errors ->
      with {:ok, body} <- call(client, url_fun.(relay)),
           {:ok, value} <- accept(fun, body) do
        {:halt, {:ok, value}}
      else
        {:error, reason} -> {:cont, [{relay.url, Transport.bound(reason)} | errors]}
      end
    end)
    |> case do
      {:ok, _} = ok -> ok
      errors -> {:error, {:all_relays_failed, Enum.reverse(errors)}}
    end
  end

  defp call(client, url) do
    case client.transport.get(url, client.transport_opts) do
      {:ok, body} when is_map(body) -> {:ok, body}
      {:error, _reason} = error -> error
      other -> {:error, {:invalid_transport_result, other}}
    end
  rescue
    exception -> {:error, {:transport_raised, exception}}
  catch
    kind, value -> {:error, {:transport_raised, {kind, value}}}
  end

  # `fun` is this library's own parsing and verification, so a raise there is
  # a bug (or a NIF that failed to load); it still fails only this relay.
  defp accept(fun, body) do
    case fun.(body) do
      {:ok, _value} = ok -> ok
      {:error, _reason} = error -> error
    end
  rescue
    exception -> {:error, {:raised, exception}}
  catch
    kind, value -> {:error, {:raised, {kind, value}}}
  end

  defp chain(client, opts) do
    case {Keyword.get(opts, :chain), Keyword.get(opts, :chain_hash)} do
      {%ChainInfo{} = chain, _} ->
        with {:ok, chain} <- ChainInfo.check_hash(chain), do: supported(chain)

      {nil, nil} ->
        {:error, :missing_root_of_trust}

      {nil, hash} ->
        fetch_chain(client, hash)

      {other, _} ->
        {:error, {:invalid_chain, other}}
    end
  end

  defp fetch_chain(client, hash) do
    with {:ok, pinned} <- decode_hash(hash) do
      case Chains.by_hash(pinned) do
        {:ok, info} -> {:ok, info}
        :error -> fetch_info(client, pinned)
      end
    end
  end

  defp fetch_info(client, pinned) do
    hex = Codec.encode(pinned)

    client
    |> first_ok(&Relay.info_url(&1, hex), &accept_info(&1, pinned))
    |> unanimous_scheme()
  end

  defp accept_info(body, pinned) do
    case ChainInfo.from_map(body) do
      {:ok, %ChainInfo{chain_hash: ^pinned} = info} -> supported(info)
      {:ok, %ChainInfo{chain_hash: other}} -> {:error, {:wrong_chain, other}}
      {:error, _} = error -> error
    end
  end

  defp supported(%ChainInfo{scheme: id} = info) do
    with {:ok, _scheme} <- Scheme.fetch(id), do: {:ok, info}
  end

  # The scheme is not covered by the chain hash, so each relay's claim is
  # checked on its own, and a chain is reported unsupported only when every
  # relay names the same unsupported scheme.
  defp unanimous_scheme(
         {:error, {:all_relays_failed, [{_, {:unsupported_scheme, _} = reason} | rest]}} = error
       ) do
    if Enum.all?(rest, &match?({_, ^reason}, &1)), do: {:error, reason}, else: error
  end

  defp unanimous_scheme(result), do: result

  defp decode_hash(<<_::256>> = raw), do: {:ok, raw}

  defp decode_hash(hex) when is_binary(hex) and byte_size(hex) == 64 do
    case Base.decode16(hex, case: :mixed) do
      {:ok, raw} -> {:ok, raw}
      :error -> {:error, {:invalid_chain_hash, hex}}
    end
  end

  defp decode_hash(other), do: {:error, {:invalid_chain_hash, other}}

  defp relays([_ | _] = specs) do
    Enum.reduce_while(specs, {:ok, []}, fn spec, {:ok, acc} ->
      case Relay.new(spec) do
        {:ok, relay} -> {:cont, {:ok, [relay | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, relays} -> {:ok, Enum.reverse(relays)}
      error -> error
    end
  end

  defp relays(other), do: {:error, {:invalid_relays, other}}

  defp transport(module) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :get, 2),
      do: {:ok, module},
      else: {:error, {:invalid_transport, module}}
  end

  defp transport(other), do: {:error, {:invalid_transport, other}}

  @doc false
  # The client with its credential-bearing fields replaced, for status and
  # crash reports (see Drand.Watcher.format_status/1). Inspect leaves out the
  # same fields.
  @spec redact(t()) :: %__MODULE__{transport_opts: :redacted}
  def redact(%__MODULE__{} = client), do: %{client | transport_opts: :redacted}
end

defimpl Inspect, for: Drand.Client do
  import Inspect.Algebra

  def inspect(client, opts) do
    fields = [chain: client.chain, relays: client.relays, transport: client.transport]

    container_doc("#Drand.Client<", fields, ">", opts, fn {name, value}, opts ->
      concat(["#{name}: ", to_doc(value, opts)])
    end)
  end
end
