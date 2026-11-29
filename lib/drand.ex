defmodule Drand do
  @moduledoc """
  A client for [drand](https://drand.love), the League of Entropy's
  distributed randomness beacon.

  It fetches rounds from drand's HTTP relays, verifies each round's BLS
  signature against a pinned chain before returning it, and can watch a chain
  for new rounds.

      {:ok, client} = Drand.Client.new(chain: Drand.Chains.quicknet())

      {:ok, beacon} = Drand.latest(client)
      {:ok, beacon} = Drand.get(client, 1_000_000)

      beacon.round       #=> 1000000
      beacon.randomness  #=> <<32 bytes>>

  Every function that returns a `Drand.Beacon` has already verified it. If one
  relay fails, serves malformed data or serves a round that does not verify,
  the next relay is tried; the call fails only when every relay has.

  ## The shape of this API

  It follows drand's Go client, whose interface is `Get`, `Watch`, `Info` and
  `RoundAt`:

  | Go client | Here |
  |---|---|
  | `client.New(From(...), WithChainHash(...))` | `Drand.Client.new/1` |
  | `Get(ctx, round)` | `get/2`, and `latest/2` for round 0 |
  | `Watch(ctx)` | `Drand.Watcher.start_link/1`, `Drand.Watcher.stream/2` |
  | `Info(ctx)` | `info/1` |
  | `RoundAt(time)` | `round_at/2`, and `round_time/2` for the inverse |
  | verifying client | `verify/2`, `Drand.Verify.verify_chain/2` |
  """

  alias Drand.{Beacon, ChainInfo, Client, Relay, Verify}

  @typedoc "A client, or a chain's info, where only the chain's timing is needed."
  @type chain :: Client.t() | ChainInfo.t()

  @doc "Builds a client. See `Drand.Client.new/1`."
  @spec new([Client.option()]) :: {:ok, Client.t()} | {:error, term()}
  defdelegate new(opts), to: Client

  @doc """
  Fetches and verifies one round.

  The relay's answer must be that round: a relay that answers with another
  round, even a valid one, is skipped.
  """
  @spec get(Client.t(), pos_integer()) :: {:ok, Beacon.t()} | {:error, term()}
  def get(%Client{} = client, round) when is_integer(round) and round > 0 do
    fetch(client, round, fn
      %Beacon{round: ^round} -> :ok
      %Beacon{round: other} -> {:error, {:round_mismatch, expected: round, got: other}}
    end)
  end

  @doc """
  Fetches and verifies the latest round.

  ## Options

  - `:max_lag` - the most rounds the answer may trail the round the clock says
    exists (`round_at/2`). A relay whose latest round is older is skipped, and
    if every relay is behind the call returns their `{:stale, round, expected}`
    errors. A stalled beacon keeps answering with an old round, so set this
    wherever freshness matters. Off by default.
  - `:now` - the time to measure lag against (default `DateTime.utc_now/0`)
  """
  @spec latest(Client.t(), keyword()) :: {:ok, Beacon.t()} | {:error, term()}
  def latest(%Client{} = client, opts \\ []) do
    case Keyword.get(opts, :max_lag) do
      nil ->
        fetch(client, :latest, fn _beacon -> :ok end)

      max_lag when is_integer(max_lag) and max_lag >= 0 ->
        expected = round_at(client, Keyword.get_lazy(opts, :now, &DateTime.utc_now/0))
        fetch(client, :latest, &check_lag(&1, expected, max_lag))
    end
  end

  defp check_lag(%Beacon{round: round}, expected, max_lag) do
    if expected - round > max_lag, do: {:error, {:stale, round, expected}}, else: :ok
  end

  @doc "The client's chain info."
  @spec info(Client.t()) :: ChainInfo.t()
  def info(%Client{chain: chain}), do: chain

  @doc """
  Verifies a beacon against the client's chain, or against chain info. Use
  this for a beacon from storage or another source; rounds from `get/2` and
  `latest/2` are already verified.
  """
  @spec verify(chain(), Beacon.t()) :: :ok | {:error, Verify.reason()}
  def verify(chain, %Beacon{} = beacon), do: Verify.verify(chain_info(chain), beacon)

  @doc """
  The newest round the chain has produced at `time`: 0 before genesis, 1 from
  genesis, and one more every period after.

      iex> Drand.round_at(Drand.Chains.quicknet(), ~U[2023-08-23 15:09:27Z])
      1
      iex> Drand.round_at(Drand.Chains.quicknet(), ~U[2023-08-23 15:09:30Z])
      2
      iex> Drand.round_at(Drand.Chains.quicknet(), ~U[2023-08-23 15:09:26Z])
      0
  """
  @spec round_at(chain(), DateTime.t()) :: non_neg_integer()
  def round_at(chain, time \\ DateTime.utc_now()) do
    %ChainInfo{genesis_time: genesis, period: period} = chain_info(chain)

    case DateTime.to_unix(time) - genesis do
      elapsed when elapsed < 0 -> 0
      elapsed -> div(elapsed, period) + 1
    end
  end

  @doc """
  The time a round is produced: `genesis_time + (round - 1) * period`.

      iex> Drand.round_time(Drand.Chains.quicknet(), 2)
      ~U[2023-08-23 15:09:30Z]
  """
  @spec round_time(chain(), pos_integer()) :: DateTime.t()
  def round_time(chain, round) when is_integer(round) and round > 0 do
    %ChainInfo{genesis_time: genesis, period: period} = chain_info(chain)
    DateTime.from_unix!(genesis + (round - 1) * period)
  end

  defp fetch(client, round, accept) do
    hex = ChainInfo.hex_hash(client.chain)

    Client.first_ok(client, &Relay.round_url(&1, hex, round), fn body ->
      with {:ok, beacon} <- Beacon.from_map(body),
           :ok <- accept.(beacon),
           :ok <- Verify.verify(client.chain, beacon) do
        {:ok, beacon}
      end
    end)
  end

  defp chain_info(%Client{chain: chain}), do: chain
  defp chain_info(%ChainInfo{} = chain), do: chain
end
