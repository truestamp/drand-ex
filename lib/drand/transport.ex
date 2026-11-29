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
  """

  @callback get(url :: String.t(), opts :: keyword()) :: {:ok, map()} | {:error, term()}
end
