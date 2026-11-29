defmodule Drand.Relay do
  @moduledoc """
  A drand HTTP relay and which API version to call it with.

  The drand.sh relays serve both the v2 and the v1 API; most others, such as
  Cloudflare's, serve only v1. Both return the same chains and the same
  signed rounds.

      iex> Drand.Relay.new("https://api.drand.sh/")
      {:ok, %Drand.Relay{url: "https://api.drand.sh", api: :v2}}

      iex> Drand.Relay.new({"https://drand.cloudflare.com", :v1})
      {:ok, %Drand.Relay{url: "https://drand.cloudflare.com", api: :v1}}

  A relay URL is an `http` or `https` base URL with a host, and optionally a
  port and a path prefix. It may not carry credentials, a query or a
  fragment: request paths are appended to it, and its URL appears in error
  tuples, which are often logged. Send credentials through the transport
  instead, such as
  `transport_opts: [req_options: [auth: {:basic, "user:pass"}]]` for
  `Drand.HTTP`.
  """

  import Drand.Codec, only: [is_round: 1]

  @enforce_keys [:url]
  defstruct [:url, api: :v2]

  @type api :: :v1 | :v2
  @type t :: %__MODULE__{url: String.t(), api: api()}
  @typedoc "Anything `new/1` accepts."
  @type spec :: t() | String.t() | {String.t(), api()}

  @doc """
  Builds a relay from a URL (v2 assumed), a `{url, api}` tuple or a relay.
  Trailing slashes are removed.

  An invalid relay gives `{:error, {:invalid_relay, spec}}`, with everything
  from `//` up to the last `@` in the URL replaced by `[redacted]`, so any
  credentials are hidden even when they make the URL unparsable.

      iex> Drand.Relay.new("https://user:secret@relay.example")
      {:error, {:invalid_relay, {"https://[redacted]@relay.example", :v2}}}

      iex> Drand.Relay.new("https://user:se#cr/et@relay.example")
      {:error, {:invalid_relay, {"https://[redacted]@relay.example", :v2}}}
  """
  @spec new(spec()) :: {:ok, t()} | {:error, {:invalid_relay, term()}}
  def new(%__MODULE__{} = relay), do: new({relay.url, relay.api})
  def new(url) when is_binary(url), do: new({url, :v2})

  def new({url, api}) when is_binary(url) and api in [:v1, :v2] do
    # URI.new/1 raises on a binary that is not UTF-8.
    case String.valid?(url) and URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, %__MODULE__{url: String.trim_trailing(url, "/"), api: api}}

      _ ->
        {:error, {:invalid_relay, {redact(url), api}}}
    end
  end

  def new({url, api}) when is_binary(url), do: {:error, {:invalid_relay, {redact(url), api}}}
  def new(other), do: {:error, {:invalid_relay, other}}

  # Hides everything from "//" up to the last "@", whether or not the URL
  # parses, so credentials never reach an error tuple. A password holding an
  # unencoded "/", "?" or "#" ends the authority early, so the last "@" is
  # the only safe end. This can hide part of a path holding "@" too, which is
  # the safe way to be wrong.
  defp redact(url), do: Regex.replace(~r{//.*@}s, url, "//[redacted]@")

  @doc "The URL of a chain's info on this relay."
  @spec info_url(t(), String.t()) :: String.t()
  def info_url(%__MODULE__{api: :v2, url: url}, hex_hash), do: "#{url}/v2/chains/#{hex_hash}/info"
  def info_url(%__MODULE__{api: :v1, url: url}, hex_hash), do: "#{url}/#{hex_hash}/info"

  @doc "The URL of a round (or the latest round) of a chain on this relay."
  @spec round_url(t(), String.t(), Drand.Beacon.round() | :latest) :: String.t()
  def round_url(%__MODULE__{api: :v2, url: url}, hex_hash, round),
    do: "#{url}/v2/chains/#{hex_hash}/rounds/#{segment(round)}"

  def round_url(%__MODULE__{api: :v1, url: url}, hex_hash, round),
    do: "#{url}/#{hex_hash}/public/#{segment(round)}"

  defp segment(:latest), do: "latest"
  defp segment(round) when is_round(round), do: Integer.to_string(round)
end
