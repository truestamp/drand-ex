defmodule Drand.Test.Fixtures do
  @moduledoc false

  alias Drand.Test.Vectors

  defmodule StubTransport do
    @moduledoc false
    # A transport answering from a function in transport_opts, and reporting
    # each URL it was asked for to the test process.
    @behaviour Drand.Transport

    @impl true
    def get(url, opts) do
      if pid = opts[:notify], do: send(pid, {:requested, url})
      Keyword.fetch!(opts, :respond).(url)
    end
  end

  @doc "A quicknet client over StubTransport, answering by URL from `routes`."
  def stub_client(routes, opts \\ []) do
    respond = &route(routes, &1)

    Drand.Client.new!(
      Keyword.merge(
        [
          chain: Drand.Chains.quicknet(),
          relays: ["https://one.example", "https://two.example"],
          transport: StubTransport,
          transport_opts: [respond: respond, notify: self()]
        ],
        opts
      )
    )
  end

  defp route(routes, url) do
    Enum.find_value(routes, {:error, {:http_status, 404}}, fn {pattern, response} ->
      String.contains?(url, pattern) && response
    end)
  end

  @doc "A real quicknet round in v2 JSON shape."
  def quicknet_round(index \\ 0) do
    beacon = Enum.at(Vectors.live("mainnet-quicknet")["beacons"], index)
    Map.take(beacon, ["round", "signature"])
  end
end
