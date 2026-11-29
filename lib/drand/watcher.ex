defmodule Drand.Watcher do
  @moduledoc """
  Watches a chain and delivers each new round as it is produced.

  drand's HTTP relays have no push: no SSE, no WebSocket, and the v2
  `/rounds/next` endpoint is not usable on the public relays. drand's own Go
  and JavaScript clients watch over HTTP by polling, and so does this. Rounds
  are produced on a fixed schedule (`Drand.round_time/2`), so the watcher
  sleeps until a round is due, adds a short `:delay` for the network to
  publish it, and fetches it once. That is one request per round delivered.

  ## Messages

  The watcher sends its subscriber (the process that started it, unless
  `:subscriber` says otherwise):

  - `{:drand_beacon, watcher, %Drand.Beacon{}}` for each round, verified
  - `{:drand_missed, watcher, round, reason}` for a round it could not fetch
    before the next one was due

  It stops when the subscriber exits.

  ## Rounds

  The first round delivered is the current one. After that each round is
  delivered once, in order. Rounds missed while a fetch was failing are not
  delivered late: the watcher moves on to the newest round, as drand's
  clients do. With `every: n`, only rounds divisible by `n` are delivered, which
  suits a fast chain such as quicknet (3s) when a round a minute is enough
  (`every: 20`).

  ## Example

      {:ok, client} = Drand.Client.new(chain: Drand.Chains.quicknet())
      {:ok, _pid} = Drand.Watcher.start_link(client: client, every: 20)

      receive do
        {:drand_beacon, _watcher, beacon} -> beacon.round
      end
  """

  use GenServer

  alias Drand.Client

  @type option ::
          {:client, Client.t()}
          | {:subscriber, pid()}
          | {:every, pos_integer()}
          | {:delay, non_neg_integer()}
          | {:retry, pos_integer()}
          | {:fetch, (pos_integer() -> {:ok, Drand.Beacon.t()} | {:error, term()})}
          | GenServer.option()

  @doc """
  Starts a watcher linked to the caller.

  ## Options

  - `:client` (required) - the `Drand.Client` to fetch with
  - `:subscriber` - the pid to send rounds to (default: the caller)
  - `:every` - deliver only rounds divisible by this (default 1, every round)
  - `:delay` - milliseconds after a round's time before fetching it
    (default 500)
  - `:retry` - milliseconds between attempts at a round that failed
    (default 1000)
  - `:fetch` - a function from round number to `{:ok, beacon}` or
    `{:error, reason}`, replacing `Drand.get(client, round)`; for routing
    fetches elsewhere, or for tests
  - `:name` and other `GenServer` options
  """
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts) do
    {gen_opts, opts} =
      Keyword.split(opts, [:name, :timeout, :debug, :spawn_opt, :hibernate_after])

    GenServer.start_link(__MODULE__, Keyword.put_new(opts, :subscriber, self()), gen_opts)
  end

  @doc """
  Returns a lazy stream of verified rounds as they are produced.

  The stream runs a watcher linked to the consuming process and stops it when
  the stream halts. Missed rounds are skipped. Takes the options of
  `start_link/1` except `:subscriber`.

      client
      |> Drand.Watcher.stream(every: 20)
      |> Stream.take(3)
      |> Enum.map(& &1.round)
  """
  @spec stream(Client.t(), [option()]) :: Enumerable.t(Drand.Beacon.t())
  def stream(%Client{} = client, opts \\ []) do
    Stream.resource(
      fn ->
        {:ok, pid} = start_link(Keyword.merge(opts, client: client, subscriber: self()))
        pid
      end,
      fn pid ->
        receive do
          {:drand_beacon, ^pid, beacon} -> {[beacon], pid}
          {:drand_missed, ^pid, _round, _reason} -> {[], pid}
        end
      end,
      fn pid ->
        Process.unlink(pid)
        GenServer.stop(pid)
        flush(pid)
      end
    )
  end

  @impl GenServer
  def init(opts) do
    client = Keyword.fetch!(opts, :client)
    subscriber = Keyword.fetch!(opts, :subscriber)
    Process.monitor(subscriber)

    state = %{
      client: client,
      subscriber: subscriber,
      every: positive(Keyword.get(opts, :every, 1), :every),
      delay: Keyword.get(opts, :delay, 500),
      retry: positive(Keyword.get(opts, :retry, 1000), :retry),
      fetch: Keyword.get(opts, :fetch, &Drand.get(client, &1)),
      target: nil
    }

    {:ok, schedule(%{state | target: first_target(state)})}
  end

  @impl GenServer
  def handle_info(:tick, state) do
    case state.fetch.(state.target) do
      {:ok, beacon} ->
        send(state.subscriber, {:drand_beacon, self(), beacon})
        {:noreply, advance(state)}

      {:error, reason} ->
        if now_ms() + state.retry < due_ms(state, next_aligned(state, state.target)) do
          Process.send_after(self(), :tick, state.retry)
          {:noreply, state}
        else
          send(state.subscriber, {:drand_missed, self(), state.target, reason})
          {:noreply, advance(state)}
        end
    end
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, %{subscriber: pid} = state) do
    {:stop, :normal, state}
  end

  # The newest aligned round not yet delivered: never one already passed, so a
  # slow fetch or a long outage skips ahead instead of replaying.
  defp advance(state) do
    current = Drand.round_at(state.client, DateTime.utc_now())
    schedule(%{state | target: next_aligned(state, max(state.target, current))})
  end

  defp first_target(state) do
    current = max(Drand.round_at(state.client, DateTime.utc_now()), 1)
    if rem(current, state.every) == 0, do: current, else: next_aligned(state, current)
  end

  defp next_aligned(%{every: every}, round), do: (div(round, every) + 1) * every

  defp schedule(state) do
    wait = max(due_ms(state, state.target) + state.delay - now_ms(), 0)
    Process.send_after(self(), :tick, wait)
    state
  end

  defp due_ms(state, round),
    do: state.client |> Drand.round_time(round) |> DateTime.to_unix(:millisecond)

  defp now_ms, do: System.os_time(:millisecond)

  defp positive(value, _name) when is_integer(value) and value > 0, do: value

  defp positive(value, name),
    do: raise(ArgumentError, "#{name} must be a positive integer, got: #{inspect(value)}")

  defp flush(pid) do
    receive do
      {:drand_beacon, ^pid, _} -> flush(pid)
      {:drand_missed, ^pid, _, _} -> flush(pid)
    after
      0 -> :ok
    end
  end
end
