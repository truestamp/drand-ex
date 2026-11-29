defmodule Drand.HTTP do
  @moduledoc """
  The default `Drand.Transport`, over `Req`.

  Retries are off (failover to the next relay is the retry) and timeouts are
  short, since a round is only the newest for one period. Pass
  `transport_opts: [req_options: [...]]` to `Drand.Client.new/1` to change
  them or add any other `Req` option.
  """

  @behaviour Drand.Transport

  @defaults [retry: false, receive_timeout: 10_000, connect_options: [timeout: 5_000]]

  @impl Drand.Transport
  def get(url, opts) do
    req_options = Keyword.merge(@defaults, Keyword.get(opts, :req_options, []))

    case Req.get(url, req_options) do
      {:ok, %Req.Response{status: 200, body: body}} -> decode(body)
      {:ok, %Req.Response{status: status}} -> {:error, {:http_status, status}}
      {:error, exception} -> {:error, {:transport, exception}}
    end
  end

  # Req decodes a JSON content type itself; a relay that omits the header
  # still gets its body parsed.
  defp decode(body) when is_map(body), do: {:ok, body}

  defp decode(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, :invalid_json}
    end
  end

  defp decode(_body), do: {:error, :invalid_json}
end
