defmodule Drand.Watcher do
  @moduledoc """
  Watches a chain and delivers each new round as it is produced.

  drand's HTTP relays have no push: no SSE and no WebSocket. The v2
  `/rounds/next` endpoint fails (500) on the mainnet relays and is absent on
  Cloudflare; only the testnet relays serve it. drand's own Go and JavaScript
  clients watch over HTTP by polling, and so does this. Rounds are produced on
  a fixed schedule (`Drand.round_time/2`), so the watcher sleeps until a round
  is due, adds a short `:delay` for the network to publish it, and fetches it
  once. That is one request per round delivered.

  ## Messages

  The watcher sends its subscriber (the process that started it, unless
  `:subscriber` says otherwise):

  - `{:drand_beacon, watcher, %Drand.Beacon{}}` for each round
  - `{:drand_missed, watcher, round, reason}` for a round it tried to fetch
    and could not before the next one was due

  A round skipped without an attempt, after a stall or a slow fetch (see
  Rounds), gets no message; compare round numbers to detect such gaps.

  With the default fetch, every beacon delivered has been verified by
  `Drand.get/3`, and `reason` is the error it returned. A custom `:fetch`
  replaces that call, so its beacons are delivered unverified (see `:fetch`
  in `start_link/1`). The watcher still checks each one is for the round it
  asked for, and a fetch that misbehaves costs a round, never the watcher:

  - `{:round_mismatch, expected: round, got: other}` for a beacon of another
    round
  - `{:invalid_fetch_result, value}` for a result other than `{:ok,
    %Drand.Beacon{}}` or `{:error, reason}`
  - `{:fetch_raised, exception}` or `{:fetch_raised, {kind, value}}` for a
    fetch that raised, threw or exited

  Terms the fetch supplies are cut down to `{:truncated, description}` past
  1 KiB. A failed fetch is retried every `:retry` milliseconds while its round
  is still the newest.

  The watcher monitors its subscriber and stops, with reason `:normal`, when
  the subscriber exits.

  ## Rounds

  The first round delivered is the current one. After that each round is
  delivered at most once, in increasing order. A round is skipped only when a
  newer one is already due: after a failing fetch, a slow one, or a timer
  that fired late because the machine slept or the scheduler stalled. The
  watcher then moves on to the newest round, as drand's clients do, and never
  delivers a round it has passed. With `every: n`, only rounds divisible by
  `n` are delivered, which suits a fast chain such as quicknet (3s) when a
  round a minute is enough (`every: 20`).

  ## Clock

  Round times come from this machine's wall clock, as in drand's own
  clients, so the host should keep its clock synchronised (NTP). A clock
  that runs ahead by more than about `period - retry` asks for every round
  before it exists, so every round arrives as `:drand_missed`. A clock that
  runs behind delivers every round late by the difference. If the clock
  steps backwards the watcher waits for it to catch up, and if it steps
  forwards the watcher moves on to the newest round; neither makes it repeat
  or reorder a round.

  A forward step that is later undone, such as a bad NTP step that is then
  corrected, has a cost. While the clock is ahead the watcher asks for
  rounds that relays do not have yet, which fail and are retried or reported
  missed. Once the clock is set back, the watcher still waits for the round
  it had moved on to, so it delivers nothing for about as long as the clock
  was ahead, and the rounds in that gap are skipped without a
  `:drand_missed` message.

  ## Example

      {:ok, client} = Drand.Client.new(chain: Drand.Chains.quicknet())
      {:ok, _pid} = Drand.Watcher.start_link(client: client, every: 20)

      receive do
        {:drand_beacon, _watcher, beacon} -> beacon.round
      end

  ## Supervision

  A supervised watcher must name its subscriber, since the process that
  starts it is the supervisor (`child_spec/1` raises without `:subscriber`).
  Give the subscriber a registered name and start the watcher after it under
  a `:rest_for_one` supervisor. If the subscriber crashes, the supervisor
  restarts it and then the watcher, which finds the new process under the
  name:

      children = [
        {MyApp.RandomnessConsumer, name: MyApp.RandomnessConsumer},
        {Drand.Watcher, client: client, subscriber: MyApp.RandomnessConsumer}
      ]

      Supervisor.start_link(children, strategy: :rest_for_one)

  The child spec is `restart: :transient`: a watcher that crashes is
  restarted, and one that stops because its subscriber exited is not, so a
  subscriber that is gone for good cannot put the supervisor in a restart
  loop.
  """

  use GenServer

  import Drand.Codec, only: [is_period: 1, is_genesis_time: 1]

  alias Drand.{Beacon, ChainInfo, Client, Scheme, Transport}

  @type option ::
          {:client, Client.t()}
          | {:subscriber, pid() | atom()}
          | {:every, pos_integer()}
          | {:delay, non_neg_integer()}
          | {:retry, pos_integer()}
          | {:fetch, (pos_integer() -> {:ok, Beacon.t()} | {:error, term()})}
          | GenServer.option()

  @gen_opts [:name, :timeout, :debug, :spawn_opt, :hibernate_after]
  @defaults [every: 1, delay: 500, retry: 1000]
  @min_retry 100
  @max_every 0xFFFF_FFFF

  # What each option must be, for ArgumentError messages. :clock (a function
  # returning wall-clock milliseconds), :max_backlog and :unread (see
  # stream/2) are for tests and for stream/2, and are not documented.
  @requirements %{
    client: "a Drand.Client whose chain has valid timing",
    subscriber: "a pid or a registered name",
    every: "an integer in 1..#{@max_every}",
    delay: "a non-negative integer",
    retry: "an integer of at least #{@min_retry}",
    fetch: "a function of one argument",
    clock: "a function of no arguments",
    max_backlog: "a positive integer",
    unread: "an :atomics reference"
  }

  # The longest a timer runs before the watcher reads the clock again. Timers
  # run on monotonic time, which stops while the machine sleeps, and round
  # times are wall-clock times, so a long wait is split up to notice the
  # wall clock moving on. It also keeps every timer within send_after's range.
  @max_wait 10_000

  # stream/2: the messages from its watcher a consumer may leave unread
  # before the watcher stops, so an abandoned stream cannot fill the
  # consumer's mailbox.
  @stream_backlog 1_000

  @doc """
  Starts a watcher linked to the caller.

  ## Options

  - `:client` (required) - the `Drand.Client` to fetch with
  - `:subscriber` - the pid or registered name to send rounds to (default:
    the caller). A name is looked up once, when the watcher starts; if
    nothing is registered under it, the watcher does not start and this
    returns `:ignore`.
  - `:every` - deliver only rounds divisible by this (default 1, every round;
    at most 2^32 - 1)
  - `:delay` - milliseconds after a round's time before fetching it
    (default 500)
  - `:retry` - milliseconds between attempts at a round that failed
    (default 1000, at least #{@min_retry})
  - `:fetch` - a function from round number to `{:ok, beacon}` or
    `{:error, reason}`, replacing `Drand.get(client, round)`. The watcher
    checks the beacon is for the round asked for but does not verify it, so
    call `Drand.get/3` or `Drand.verify/2` inside it, or route requests
    through a `Drand.Transport` instead, which keeps verification. Mainly for
    tests. It runs in the watcher process, so it should return promptly.
  - `:name` and other `GenServer` options

  An invalid option raises `ArgumentError` here, in the caller, before any
  process starts. Without `:fetch`, a client whose chain uses a scheme this
  library cannot verify returns `{:error, {:unsupported_scheme, id}}`, since
  `Drand.get/3` could never return one of its rounds; with `:fetch`, the
  fetch is trusted to handle it.
  """
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    {gen_opts, opts} = Keyword.split(opts, @gen_opts)
    opts = Keyword.put_new(opts, :subscriber, self())

    case validate(opts) do
      {:ok, _opts} -> GenServer.start_link(__MODULE__, opts, gen_opts)
      {:error, {:invalid_option, option}} -> raise ArgumentError, message(option)
      {:error, _reason} = error -> error
    end
  end

  @doc """
  A child spec for running the watcher under a supervisor.

  Takes the options of `start_link/1`, and `:subscriber` is required: without
  it the supervisor itself would receive every round. The spec is
  `restart: :transient` and its id is the `:name` option, or `Drand.Watcher`.
  See "Supervision" above.
  """
  @spec child_spec([option()]) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    if !Keyword.has_key?(opts, :subscriber) do
      raise ArgumentError,
            "a supervised Drand.Watcher needs :subscriber (a pid or a registered name)"
    end

    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient
    }
  end

  @doc """
  Returns a lazy stream of rounds as they are produced.

  The stream runs a watcher that monitors the consuming process, and stops it
  when the stream halts, without waiting for a fetch in progress. The watcher
  is not linked to the consumer, so neither can take the other down through
  a link. Missed rounds are
  skipped. Takes the options of `start_link/1` except `:client`,
  `:subscriber` and the `GenServer` options, and checks them when the stream
  is built: an invalid option, or a client with an unsupported scheme and no
  `:fetch`, raises `ArgumentError` here rather than when it is enumerated.

      client
      |> Drand.Watcher.stream(every: 20)
      |> Stream.take(3)
      |> Enum.map(& &1.round)

  If the watcher exits, the stream ends: it halts when the watcher stopped
  normally, and otherwise the consumer exits with `{:watcher_down, reason}`
  the next time it waits for a round, whether or not it traps exits.

  The watcher also stops when the consuming process exits, and when 1_000 of
  the messages it sent are unread. Other messages in the consumer's mailbox
  do not count. The second rule covers a
  stream that is abandoned: enumeration suspended and never resumed (for
  example a continuation dropped after `Enumerable.reduce/3` returned
  `{:suspended, ...}`), or a `Stream.zip/2` whose other stream raised and
  whose caller rescued. Such a stream never runs its cleanup, so its watcher
  would otherwise send one message per round until the consumer exits. For a
  long-lived subscription, run `start_link/1` under a supervisor instead.
  """
  @spec stream(Client.t(), [option()]) :: Enumerable.t(Beacon.t())
  def stream(%Client{} = client, opts \\ []) when is_list(opts) do
    opts = stream_options(client, opts)
    Stream.resource(fn -> start_stream(opts) end, &next/1, &stop/1)
  end

  @impl GenServer
  def init(opts) do
    case validate(opts) do
      {:ok, opts} -> start(opts)
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl GenServer
  def handle_info({:tick, timer}, %{timer: timer} = state) do
    now = state.clock.()
    state = catch_up(state, now)

    if now < state.attempt_at do
      {:noreply, schedule(state)}
    else
      attempt(state)
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{monitor: ref} = state),
    do: {:stop, :normal, state}

  # Stray messages, such as a late reply to a call made inside a custom
  # :fetch or a superseded timer, are dropped rather than crashing the
  # watcher and, through the link, its caller.
  def handle_info(_message, state), do: {:noreply, state}

  # The client's transport options may hold credentials, and the default
  # :fetch closes over the client. Leave both out of :sys.get_status/1,
  # observer and the crash report a failing watcher logs.
  @impl GenServer
  def format_status(status), do: Map.replace_lazy(status, :state, &redact/1)

  defp redact(%{client: client} = state),
    do: %{state | client: %{client | transport_opts: :redacted}, fetch: :redacted}

  ## Options

  defp validate(opts) do
    opts = Keyword.merge(@defaults, opts)
    missing = for key <- [:client, :subscriber], not Keyword.has_key?(opts, key), do: {key, nil}

    case Enum.find(missing ++ opts, fn {name, value} -> not valid?(name, value) end) do
      nil -> check_scheme(opts)
      option -> {:error, {:invalid_option, option}}
    end
  end

  defp valid?(:client, %Client{chain: %ChainInfo{period: period, genesis_time: genesis}})
       when is_period(period) and is_genesis_time(genesis),
       do: true

  defp valid?(:subscriber, pid) when is_pid(pid), do: true
  defp valid?(:subscriber, name) when is_atom(name), do: name not in [nil, true, false]
  defp valid?(:every, n) when is_integer(n), do: n >= 1 and n <= @max_every
  defp valid?(:delay, n) when is_integer(n), do: n >= 0
  defp valid?(:retry, n) when is_integer(n), do: n >= @min_retry
  defp valid?(:fetch, fun), do: is_function(fun, 1)
  defp valid?(:clock, fun), do: is_function(fun, 0)
  defp valid?(:max_backlog, n), do: is_integer(n) and n > 0
  defp valid?(:unread, ref), do: is_reference(ref)
  defp valid?(_name, _value), do: false

  # Drand.get/3 refuses a chain whose scheme it cannot verify, so without a
  # custom :fetch such a watcher could only ever report misses.
  defp check_scheme(opts) do
    if Keyword.has_key?(opts, :fetch) do
      {:ok, opts}
    else
      with {:ok, _scheme} <- Scheme.fetch(opts[:client].chain.scheme), do: {:ok, opts}
    end
  end

  defp message({name, value}) do
    case Map.fetch(@requirements, name) do
      {:ok, requirement} -> "#{name} must be #{requirement}, got: #{inspect(value)}"
      :error -> "unknown option #{inspect(name)}"
    end
  end

  ## Scheduling

  defp start(opts) do
    case subscriber_pid(opts[:subscriber]) do
      nil ->
        :ignore

      pid ->
        client = opts[:client]

        state = %{
          client: client,
          subscriber: pid,
          monitor: Process.monitor(pid),
          every: opts[:every],
          delay: opts[:delay],
          retry: opts[:retry],
          fetch: opts[:fetch] || (&Drand.get(client, &1)),
          clock: opts[:clock] || fn -> System.os_time(:millisecond) end,
          max_backlog: opts[:max_backlog],
          unread: opts[:unread],
          target: nil,
          attempt_at: nil,
          error: nil,
          timer: nil
        }

        {:ok, state |> first_target() |> schedule()}
    end
  end

  defp subscriber_pid(pid) when is_pid(pid), do: pid
  defp subscriber_pid(name), do: Process.whereis(name)

  # The current round if it is aligned, or else the next aligned one. Before
  # genesis the current round is 0, so this waits for the first.
  defp first_target(state) do
    current = max(round_at(state, state.clock.()), 1)
    target = if rem(current, state.every) == 0, do: current, else: next_aligned(state, current)
    retarget(state, target)
  end

  defp retarget(state, round),
    do: %{state | target: round, attempt_at: due(state, round) + state.delay, error: nil}

  # A tick that fires late (system sleep, a stalled scheduler, the wall clock
  # stepping forward) moves to the newest aligned round whose fetch time has
  # passed, rather than fetching the round planned before the stall. The
  # superseded round is reported missed if an attempt at it had failed. The
  # target only ever rises, so a clock stepping back cannot repeat a round.
  defp catch_up(state, now) do
    newest = aligned_floor(state, round_at(state, now - state.delay))

    if newest > state.target do
      if state.error, do: notify(state, {:drand_missed, self(), state.target, state.error})
      retarget(state, newest)
    else
      state
    end
  end

  defp attempt(state) do
    case safe_fetch(state) do
      {:ok, beacon} ->
        notify(state, {:drand_beacon, self(), beacon})
        advance(state)

      {:error, reason} ->
        retry_at = state.clock.() + state.retry

        # The next round is fetched `delay` after its time, so a retry is
        # worth making until then.
        if retry_at < due(state, next_aligned(state, state.target)) + state.delay do
          {:noreply, schedule(%{state | attempt_at: retry_at, error: reason})}
        else
          notify(state, {:drand_missed, self(), state.target, reason})
          advance(state)
        end
    end
  end

  # The next aligned round, or a newer one if it is already due: a slow fetch
  # moves on to the newest round instead of skipping it or replaying passed
  # ones. Rounds are measured at now - delay, because a round is fetched
  # `delay` after its time; measuring at now would treat every round as
  # stale once the delay is longer than the period.
  defp advance(state) do
    newest = aligned_floor(state, round_at(state, state.clock.() - state.delay))
    state = retarget(state, max(next_aligned(state, state.target), newest))

    if backlogged?(state), do: {:stop, :normal, state}, else: {:noreply, schedule(state)}
  end

  defp schedule(state) do
    timer = make_ref()
    wait = (state.attempt_at - state.clock.()) |> max(0) |> min(@max_wait)
    Process.send_after(self(), {:tick, timer}, wait)
    %{state | timer: timer}
  end

  # The wall-clock millisecond a round is produced, and the newest round
  # produced at a wall-clock millisecond: Drand.round_time/2 and
  # Drand.round_at/2 in integer milliseconds, so no round number or clock
  # reading can make them raise.
  defp due(%{client: %{chain: chain}}, round),
    do: (chain.genesis_time + (round - 1) * chain.period) * 1000

  defp round_at(%{client: %{chain: chain}}, ms) do
    since = ms - chain.genesis_time * 1000
    if since < 0, do: 0, else: div(since, chain.period * 1000) + 1
  end

  defp next_aligned(%{every: every}, round), do: (div(round, every) + 1) * every
  defp aligned_floor(%{every: every}, round), do: div(round, every) * every

  ## Fetching and delivering

  # The fetch may be the caller's code: a raise, throw, exit or odd return
  # becomes a missed round rather than a crash that the link would carry to
  # the subscriber, and a beacon must be the round asked for, as Drand.get/3
  # requires. Terms the fetch supplies are bounded, since they end up in
  # messages and logs.
  defp safe_fetch(%{fetch: fetch, target: target}) do
    case fetch.(target) do
      {:ok, %Beacon{round: ^target}} = ok ->
        ok

      {:ok, %Beacon{round: other}} ->
        {:error, {:round_mismatch, expected: target, got: Transport.bound(other)}}

      {:error, _reason} = error ->
        error

      other ->
        {:error, {:invalid_fetch_result, Transport.bound(other)}}
    end
  rescue
    exception -> {:error, {:fetch_raised, Transport.bound(exception)}}
  catch
    kind, value -> {:error, {:fetch_raised, Transport.bound({kind, value})}}
  end

  # A stream's watcher counts the messages it sends in :unread, and the
  # stream counts them back down as it reads them.
  defp notify(state, message) do
    send(state.subscriber, message)
    if state.unread, do: :atomics.add(state.unread, 1, 1)
  end

  defp backlogged?(%{max_backlog: max, unread: unread}) when is_integer(max) and unread != nil,
    do: :atomics.get(unread, 1) >= max

  defp backlogged?(_state), do: false

  ## stream/2

  defp stream_options(client, opts) do
    case Keyword.take(opts, [:client, :subscriber | @gen_opts]) do
      [] -> :ok
      taken -> raise ArgumentError, "stream/2 does not take #{inspect(Keyword.keys(taken))}"
    end

    opts = Keyword.merge([client: client, max_backlog: @stream_backlog], opts)

    case validate([{:subscriber, self()} | opts]) do
      {:ok, _opts} ->
        opts

      {:error, {:invalid_option, option}} ->
        raise ArgumentError, message(option)

      {:error, {:unsupported_scheme, id}} ->
        raise ArgumentError, "unsupported scheme #{inspect(id)}; give a :fetch to watch it"
    end
  end

  # The watcher is not linked: it monitors the consumer and stops when the
  # consumer exits, and the consumer monitors it, so that a watcher that dies
  # always ends the stream with {:watcher_down, reason}. The options were
  # checked by stream_options/2.
  defp start_stream(opts) do
    unread = :atomics.new(1, signed: true)
    {:ok, pid} = GenServer.start(__MODULE__, [subscriber: self(), unread: unread] ++ opts)
    {pid, Process.monitor(pid), unread}
  end

  defp next({pid, ref, unread} = acc) do
    receive do
      {:drand_beacon, ^pid, beacon} ->
        :atomics.sub(unread, 1, 1)
        {[beacon], acc}

      {:drand_missed, ^pid, _round, _reason} ->
        :atomics.sub(unread, 1, 1)
        {[], acc}

      {:DOWN, ^ref, :process, ^pid, :normal} ->
        {:halt, acc}

      {:DOWN, ^ref, :process, ^pid, reason} ->
        exit({:watcher_down, reason})
    end
  end

  # Stops the watcher without waiting for a fetch in progress (the watcher
  # has no terminate/2 to skip), then drops anything it sent. Safe on a
  # watcher that has already exited: the new monitor reports :noproc at once.
  defp stop({pid, ref, _unread}) do
    Process.demonitor(ref, [:flush])
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> flush(pid)
    end
  end

  defp flush(pid) do
    receive do
      {:drand_beacon, ^pid, _} -> flush(pid)
      {:drand_missed, ^pid, _, _} -> flush(pid)
    after
      0 -> :ok
    end
  end
end
