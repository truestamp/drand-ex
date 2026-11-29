defmodule Drand.HTTPTest do
  use ExUnit.Case, async: true

  alias Drand.HTTP

  defp get(stub) do
    Req.Test.stub(__MODULE__, stub)
    HTTP.get("https://relay.example/x", req_options: [plug: {Req.Test, __MODULE__}])
  end

  test "returns a JSON object body" do
    assert get(&Req.Test.json(&1, %{"round" => 1})) == {:ok, %{"round" => 1}}
  end

  test "parses a JSON body sent without a JSON content type" do
    assert get(&Plug.Conn.send_resp(&1, 200, ~s({"round":2}))) == {:ok, %{"round" => 2}}
  end

  test "rejects a body that is not a JSON object" do
    assert get(&Plug.Conn.send_resp(&1, 200, "not json")) == {:error, :invalid_json}
    assert get(&Plug.Conn.send_resp(&1, 200, "[1,2]")) == {:error, :invalid_json}
    assert get(&Req.Test.json(&1, [1, 2])) == {:error, :invalid_json}
  end

  test "reports a non-200 status" do
    assert get(&Plug.Conn.send_resp(&1, 500, "Failed to get beacon")) ==
             {:error, {:http_status, 500}}
  end

  test "reports a transport failure" do
    assert {:error, {:transport, %Req.TransportError{reason: :econnrefused}}} =
             get(&Req.Test.transport_error(&1, :econnrefused))
  end
end
