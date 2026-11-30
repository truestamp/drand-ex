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

  Every function in this module that returns a `Drand.Beacon` has verified
  it first. (So does `Drand.Watcher`, unless it is given its own `:fetch`
  function.) If one relay fails, serves malformed data or serves a round that
  does not verify, the next relay is tried, and the call returns an error only
  when every relay has failed. This holds for a custom `Drand.Transport` too:
  one that raises, throws, exits or returns something else fails only the
  relay it was called for. The default transport bounds each request in size
  and time (see `Drand.HTTP`), so a hostile relay cannot hold a call open or
  fill memory.

  Bad arguments give `{:error, reason}` rather than an exception: a round
  outside `1..2^64-1` (`{:invalid_round, round}`), a round that cannot exist
  yet (`{:future_round, round, latest_possible}`), or an unknown or invalid
  option (`{:invalid_option, {name, value}}`). Options that are not a keyword
  list give `{:invalid_option, term}`, where `term` is the first element that
  is not a `{name, value}` pair, or the whole argument when it is not a list.

  ## The shape of this API

  It follows drand's Go client, whose interface is `Get`, `Watch`, `Info` and
  `RoundAt`:

  | Go client | Here |
  |---|---|
  | `client.New(From(...), WithChainHash(...))` | `Drand.Client.new/1` |
  | `Get(ctx, round)` | `get/3`, and `latest/2` for round 0 |
  | `Watch(ctx)` | `Drand.Watcher.start_link/1`, `Drand.Watcher.stream/2` |
  | `Info(ctx)` | `info/1` |
  | `RoundAt(time)` | `round_at/2`, and `round_time/2` for the inverse |
  | verifying client | `verify/2`, `Drand.Verify.verify_chain/2` |
  """

  import Drand.Codec, only: [is_round: 1, is_period: 1, is_genesis_time: 1]

  alias Drand.{Beacon, ChainInfo, Client, Relay, Scheme, Verify}

  @typedoc "A client, or a chain's info, where only the chain's timing is needed."
  @type chain :: Client.t() | ChainInfo.t()

  # How far ahead of this machine's clock a round may be before get/3 and
  # latest/2 treat it as impossible: a clock running this many seconds slow
  # still works.
  @clock_skew 30

  @doc "Builds a client. See `Drand.Client.new/1`."
  @spec new([Client.option()]) :: {:ok, Client.t()} | {:error, term()}
  defdelegate new(opts), to: Client

  @doc """
  Fetches and verifies one round.

  The relay's answer must be that round: a relay that answers with another
  round, even a valid one, is skipped.

  These are refused before any request, so the error does not depend on
  which relay would have answered:

  - `{:invalid_round, round}` for anything but an integer in `1..2^64-1`.
    There is no round 0: use `latest/2` for the newest round.
  - `{:future_round, round, latest_possible}` for a round that cannot exist
    yet: one past the round after `round_at/2` gives for 30 seconds from now.
    The 30 seconds allow for a clock that runs slow; the round after allows
    for asking for a round just before it is due, which drand's relays answer
    once it is produced.

  ## Options

  - `:now` - the time to check a future round against (default
    `DateTime.utc_now/0`)
  """
  @spec get(Client.t(), Beacon.round(), keyword()) :: {:ok, Beacon.t()} | {:error, term()}
  def get(%Client{} = client, round, opts \\ []) do
    with {:ok, opts} <- options(opts, [:now]),
         :ok <- check_round(client.chain, round, now(opts)) do
      fetch(client, round, fn
        %Beacon{round: ^round} -> :ok
        %Beacon{round: other} -> {:error, {:round_mismatch, expected: round, got: other}}
      end)
    end
  end

  @doc """
  Fetches and verifies the latest round.

  ## Options

  - `:max_lag` - the most rounds the answer may trail the round the clock says
    exists (`round_at/2`). A relay whose latest round is older is skipped, and
    if every relay is behind the call returns their `{:stale, round, expected}`
    errors. A relay whose round is past the latest possible one (see `get/3`)
    is skipped with `{:future_round, round, latest_possible}`. A stalled
    beacon keeps answering with an old round, so set this wherever freshness
    matters. Off by default, or with `nil`.
  - `:now` - the time to measure lag against (default `DateTime.utc_now/0`)

  An unknown option, a `:max_lag` that is not a non-negative integer or a
  `:now` that is not a `DateTime` gives `{:error, {:invalid_option, {name,
  value}}}` before any request, so a misspelt option cannot turn the
  freshness check off. Options that are not a keyword list are refused the
  same way, with the offending element, or the whole argument when it is not
  a list, in place of `{name, value}`.
  """
  @spec latest(Client.t(), keyword()) :: {:ok, Beacon.t()} | {:error, term()}
  def latest(%Client{} = client, opts \\ []) do
    with {:ok, opts} <- options(opts, [:max_lag, :now]) do
      fetch(client, :latest, freshness(client, opts))
    end
  end

  defp freshness(client, opts) do
    case Map.get(opts, :max_lag) do
      nil ->
        fn _beacon -> :ok end

      max_lag ->
        now = now(opts)
        expected = round_at(client, now)
        latest_possible = latest_possible(client.chain, now)
        &check_lag(&1, expected, latest_possible, max_lag)
    end
  end

  defp check_lag(%Beacon{round: round}, expected, latest_possible, max_lag) do
    cond do
      round > latest_possible -> {:error, {:future_round, round, latest_possible}}
      expected - round > max_lag -> {:error, {:stale, round, expected}}
      true -> :ok
    end
  end

  @doc "The client's chain info."
  @spec info(Client.t()) :: ChainInfo.t()
  def info(%Client{chain: chain}), do: chain

  @doc """
  Verifies a beacon against the client's chain, or against chain info. Use
  this for a beacon from storage or another source; rounds from `get/3` and
  `latest/2` are already verified. See `Drand.Verify.verify/2` for the
  reasons it can return.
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

  Any `DateTime` has an answer. Raises `ArgumentError` only for chain info
  whose `period` or `genesis_time` is outside the ranges `Drand.ChainInfo`
  allows, which only a hand-built struct can have.
  """
  @spec round_at(chain(), DateTime.t()) :: non_neg_integer()
  def round_at(chain, %DateTime{} = time \\ DateTime.utc_now()),
    do: round_at_unix(timing(chain), DateTime.to_unix(time))

  @doc """
  The time a round is produced: `genesis_time + (round - 1) * period`.

      iex> Drand.round_time(Drand.Chains.quicknet(), 2)
      {:ok, ~U[2023-08-23 15:09:30Z]}

  Returns `{:error, {:invalid_round, round}}` for anything but an integer in
  `1..2^64-1`, and `{:error, :out_of_range}` for a round whose time
  `DateTime` cannot represent (after the year 9999). Raises `ArgumentError`
  for chain info with out-of-range timing, as `round_at/2` does.
  """
  @spec round_time(chain(), Beacon.round()) ::
          {:ok, DateTime.t()} | {:error, {:invalid_round, term()} | :out_of_range}
  def round_time(chain, round) do
    {genesis, period} = timing(chain)

    with :ok <- valid_round(round) do
      case DateTime.from_unix(genesis + (round - 1) * period) do
        {:ok, time} -> {:ok, time}
        {:error, _} -> {:error, :out_of_range}
      end
    end
  end

  defp fetch(client, round, accept) do
    with {:ok, _scheme} <- Scheme.fetch(client.chain.scheme) do
      hex = ChainInfo.hex_hash(client.chain)

      Client.first_ok(client, &Relay.round_url(&1, hex, round), &accept_body(client, &1, accept))
    end
  end

  defp accept_body(client, body, accept) do
    with {:ok, beacon} <- Beacon.from_map(body),
         :ok <- accept.(beacon),
         :ok <- Verify.verify(client.chain, beacon) do
      {:ok, beacon}
    end
  end

  defp valid_round(round) when is_round(round), do: :ok
  defp valid_round(round), do: {:error, {:invalid_round, round}}

  defp check_round(chain, round, now) do
    with :ok <- valid_round(round) do
      case latest_possible(chain, now) do
        latest when round <= latest -> :ok
        latest -> {:error, {:future_round, round, latest}}
      end
    end
  end

  # The newest round a relay could serve if this machine's clock were up to
  # @clock_skew seconds slow, plus the round after it, which drand.sh relays
  # serve by waiting until it is produced.
  defp latest_possible(chain, now),
    do: round_at_unix(timing(chain), DateTime.to_unix(now) + @clock_skew) + 1

  defp round_at_unix({genesis, _period}, unix) when unix < genesis, do: 0
  defp round_at_unix({genesis, period}, unix), do: div(unix - genesis, period) + 1

  defp timing(chain) do
    case chain_info(chain) do
      %ChainInfo{genesis_time: genesis, period: period}
      when is_genesis_time(genesis) and is_period(period) ->
        {genesis, period}

      _ ->
        raise ArgumentError,
              "chain info timing out of range: period must be in 1..2^32-1 and " <>
                "genesis_time a signed 64-bit integer"
    end
  end

  # Checks a keyword list against the names a function takes, and returns
  # the options as a map. As with Keyword.get/2, the first value of a
  # repeated option wins, so `[max_lag: 2] ++ defaults` keeps its override.
  defp options(opts, names) when is_list(opts) do
    Enum.reduce_while(opts, {:ok, %{}}, fn
      {name, value} = option, {:ok, acc} when is_atom(name) ->
        if name in names and valid_option?(name, value),
          do: {:cont, {:ok, Map.put_new(acc, name, value)}},
          else: {:halt, {:error, {:invalid_option, option}}}

      other, _acc ->
        {:halt, {:error, {:invalid_option, other}}}
    end)
  end

  defp options(other, _names), do: {:error, {:invalid_option, other}}

  defp valid_option?(:now, value), do: is_struct(value, DateTime)
  defp valid_option?(:max_lag, value), do: is_nil(value) or (is_integer(value) and value >= 0)

  defp now(opts), do: Map.get_lazy(opts, :now, &DateTime.utc_now/0)

  defp chain_info(%Client{chain: chain}), do: chain
  defp chain_info(%ChainInfo{} = chain), do: chain
end
