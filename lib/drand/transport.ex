defmodule Drand.Transport do
  @moduledoc """
  How a client reaches relays.

  A transport does one thing: GET a URL and return its decoded JSON body.
  Building URLs, parsing, verification and relay failover all happen above
  it, so a custom transport gets them for free. Implement this behaviour to
  route requests through your own HTTP stack, rate limiter or cache; the
  default is `Drand.HTTP`.

  `opts` is the client's `:transport_opts`, passed through unchanged.

  Return `{:ok, map}` for a 200 response with a JSON object body, and
  `{:error, reason}` for anything else; the client then tries the next relay.
  A transport that raises, throws, exits or returns anything else also fails
  only that relay: the client records `{:transport_raised, exception}`,
  `{:transport_raised, {kind, value}}` or `{:invalid_transport_result, value}`
  for it and moves on. Keep error reasons small, since they are collected
  for every relay; a reason over 1 KiB is replaced by
  `{:truncated, description}`.

  A transport should bound what a relay can make it do, as `Drand.HTTP`
  does: the size of the body it reads and the time a request may take.
  """

  @callback get(url :: String.t(), opts :: keyword()) :: {:ok, map()} | {:error, term()}

  # Error reasons are kept per relay and end up in logs and in messages to
  # Watcher subscribers, so one that a relay could make large is summarised.
  @max_reason_bytes 1024

  @doc false
  @spec bound(term()) :: term()
  def bound(reason) do
    if :erlang.external_size(reason) <= @max_reason_bytes do
      reason
    else
      description = inspect(reason, limit: 8, printable_limit: 128)
      {:truncated, String.slice(description, 0, 256)}
    end
  end
end
