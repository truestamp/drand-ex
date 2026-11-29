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
    characters). `new/1` fetches the chain info from the relays and accepts it
    only if it hashes to this value.
  """

  alias Drand.{ChainInfo, Chains, Relay}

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
    `[req_options: [receive_timeout: 2_000]]` for `Drand.HTTP`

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
  @spec first_ok(
          %__MODULE__{},
          (Relay.t() -> String.t()),
          (map() -> {:ok, term()} | {:error, term()})
        ) ::
          {:ok, term()} | {:error, {:all_relays_failed, [{String.t(), term()}]}}
  def first_ok(%__MODULE__{} = client, url_fun, fun) do
    client.relays
    |> Enum.reduce_while([], fn relay, errors ->
      with {:ok, body} <- client.transport.get(url_fun.(relay), client.transport_opts),
           {:ok, value} <- fun.(body) do
        {:halt, {:ok, value}}
      else
        {:error, reason} -> {:cont, [{relay.url, reason} | errors]}
      end
    end)
    |> case do
      {:ok, _} = ok -> ok
      errors -> {:error, {:all_relays_failed, Enum.reverse(errors)}}
    end
  end

  defp chain(client, opts) do
    case {Keyword.get(opts, :chain), Keyword.get(opts, :chain_hash)} do
      {%ChainInfo{} = chain, _} -> ChainInfo.check_hash(chain)
      {nil, nil} -> {:error, :missing_root_of_trust}
      {nil, hash} -> fetch_chain(client, hash)
      {other, _} -> {:error, {:invalid_chain, other}}
    end
  end

  defp fetch_chain(client, hash) do
    with {:ok, pinned} <- decode_hash(hash) do
      hex = Base.encode16(pinned, case: :lower)
      first_ok(client, &Relay.info_url(&1, hex), &accept_info(&1, pinned))
    end
  end

  defp accept_info(body, pinned) do
    case ChainInfo.from_map(body) do
      {:ok, %ChainInfo{chain_hash: ^pinned} = info} -> {:ok, info}
      {:ok, %ChainInfo{chain_hash: other}} -> {:error, {:wrong_chain, other}}
      {:error, _} = error -> error
    end
  end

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
end
