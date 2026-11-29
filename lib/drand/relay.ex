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
  """

  @enforce_keys [:url]
  defstruct [:url, api: :v2]

  @type api :: :v1 | :v2
  @type t :: %__MODULE__{url: String.t(), api: api()}
  @typedoc "Anything `new/1` accepts."
  @type spec :: t() | String.t() | {String.t(), api()}

  @doc "Builds a relay from a URL (v2 assumed), a `{url, api}` tuple or a relay."
  @spec new(spec()) :: {:ok, t()} | {:error, {:invalid_relay, term()}}
  def new(%__MODULE__{} = relay), do: new({relay.url, relay.api})
  def new(url) when is_binary(url), do: new({url, :v2})

  def new({url, api} = spec) when is_binary(url) and api in [:v1, :v2] do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        {:ok, %__MODULE__{url: String.trim_trailing(url, "/"), api: api}}

      _ ->
        {:error, {:invalid_relay, spec}}
    end
  end

  def new(other), do: {:error, {:invalid_relay, other}}

  @doc "The URL of a chain's info on this relay."
  @spec info_url(t(), String.t()) :: String.t()
  def info_url(%__MODULE__{api: :v2, url: url}, hex_hash), do: "#{url}/v2/chains/#{hex_hash}/info"
  def info_url(%__MODULE__{api: :v1, url: url}, hex_hash), do: "#{url}/#{hex_hash}/info"

  @doc "The URL of a round (or the latest round) of a chain on this relay."
  @spec round_url(t(), String.t(), pos_integer() | :latest) :: String.t()
  def round_url(%__MODULE__{api: :v2, url: url}, hex_hash, round),
    do: "#{url}/v2/chains/#{hex_hash}/rounds/#{segment(round)}"

  def round_url(%__MODULE__{api: :v1, url: url}, hex_hash, round),
    do: "#{url}/#{hex_hash}/public/#{segment(round)}"

  defp segment(:latest), do: "latest"
  defp segment(round) when is_integer(round) and round > 0, do: Integer.to_string(round)
end
