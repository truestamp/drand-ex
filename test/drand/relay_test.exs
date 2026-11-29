defmodule Drand.RelayTest do
  use ExUnit.Case, async: true
  doctest Drand.Relay

  alias Drand.Relay

  test "rejects what is not an http(s) URL" do
    assert Relay.new("ftp://x.example") == {:error, {:invalid_relay, {"ftp://x.example", :v2}}}

    assert Relay.new({"https://x.example", :v3}) ==
             {:error, {:invalid_relay, {"https://x.example", :v3}}}

    assert Relay.new(:nope) == {:error, {:invalid_relay, :nope}}
  end

  test "re-validates a relay struct" do
    assert Relay.new(%Relay{url: "https://x.example/", api: :v1}) ==
             {:ok, %Relay{url: "https://x.example", api: :v1}}
  end

  test "builds each API version's paths" do
    v2 = %Relay{url: "https://r", api: :v2}
    v1 = %Relay{url: "https://r", api: :v1}
    assert Relay.info_url(v2, "ab") == "https://r/v2/chains/ab/info"
    assert Relay.info_url(v1, "ab") == "https://r/ab/info"
    assert Relay.round_url(v2, "ab", :latest) == "https://r/v2/chains/ab/rounds/latest"
    assert Relay.round_url(v2, "ab", 9) == "https://r/v2/chains/ab/rounds/9"
    assert Relay.round_url(v1, "ab", :latest) == "https://r/ab/public/latest"
    assert Relay.round_url(v1, "ab", 9) == "https://r/ab/public/9"
  end
end
