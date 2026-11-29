defmodule Drand.RelayTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  doctest Drand.Relay

  alias Drand.Relay

  @rejected [
    "http://",
    "https:///path",
    "http://:80",
    "https:api.drand.sh",
    "//api.drand.sh",
    "https://api.drand.sh/?token=abc",
    "https://api.drand.sh?",
    "https://api.drand.sh/#frag",
    "https://api.drand.sh#",
    "https://api.drand.sh path",
    "https://api.drand.sh\r\nX-Injected: 1",
    "https://api.drand.sh\t",
    " https://api.drand.sh"
  ]

  @accepted [
    "https://api.drand.sh",
    "https://api.drand.sh/",
    "https://drand.cloudflare.com",
    "https://api.drand.secureweb3.com:6875",
    "https://example.com/drand/",
    "http://[::1]:8080",
    "http://127.0.0.1:4000"
  ]

  test "rejects what is not an http(s) URL" do
    assert Relay.new("ftp://x.example") == {:error, {:invalid_relay, {"ftp://x.example", :v2}}}

    assert Relay.new({"https://x.example", :v3}) ==
             {:error, {:invalid_relay, {"https://x.example", :v3}}}

    assert Relay.new(:nope) == {:error, {:invalid_relay, :nope}}
  end

  test "rejects a URL that is not UTF-8 rather than raising" do
    for url <- [<<128>>, "https://relay.example/" <> <<0xFF>>, <<"https://", 0xC3, ".example">>] do
      assert Relay.new(url) == {:error, {:invalid_relay, {url, :v2}}}
    end

    assert Drand.Client.new(chain: Drand.Chains.quicknet(), relays: [<<0xFF>>]) ==
             {:error, {:invalid_relay, {<<0xFF>>, :v2}}}
  end

  test "rejects a URL with no host, or with a query or fragment that would swallow the path" do
    for url <- @rejected do
      assert Relay.new(url) == {:error, {:invalid_relay, {url, :v2}}}, inspect(url)
    end
  end

  test "rejects credentials in the URL and never echoes them" do
    for {url, shown} <- [
          {"https://user:secret@api.drand.sh", "https://[redacted]@api.drand.sh"},
          {"https://secret@api.drand.sh/drand", "https://[redacted]@api.drand.sh/drand"},
          {"https://@api.drand.sh", "https://[redacted]@api.drand.sh"},
          {"https://user:sec ret@api.drand.sh", "https://[redacted]@api.drand.sh"},
          {"https://user:se#cret@api.drand.sh", "https://[redacted]@api.drand.sh"},
          {"https://user:se?cret@api.drand.sh", "https://[redacted]@api.drand.sh"},
          {"https://user:se/cret@api.drand.sh/drand", "https://[redacted]@api.drand.sh/drand"},
          {"https://user:p@ss@api.drand.sh", "https://[redacted]@api.drand.sh"},
          {"https://u:secret@api.drand.sh/a@b", "https://[redacted]@b"}
        ] do
      assert Relay.new(url) == {:error, {:invalid_relay, {shown, :v2}}}
      assert Relay.new({url, :v1}) == {:error, {:invalid_relay, {shown, :v1}}}
      assert Relay.new({url, :v3}) == {:error, {:invalid_relay, {shown, :v3}}}
    end
  end

  test "accepts real relay shapes and removes trailing slashes" do
    for url <- @accepted, api <- [:v1, :v2] do
      assert {:ok, %Relay{url: stored, api: ^api}} = Relay.new({url, api})
      assert stored == String.trim_trailing(url, "/")
    end

    assert Relay.new("https://example.com/drand//") ==
             {:ok, %Relay{url: "https://example.com/drand", api: :v2}}
  end

  test "re-validates a relay struct" do
    assert Relay.new(%Relay{url: "https://x.example/", api: :v1}) ==
             {:ok, %Relay{url: "https://x.example", api: :v1}}

    assert Relay.new(%Relay{url: "http://", api: :v1}) ==
             {:error, {:invalid_relay, {"http://", :v1}}}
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

    assert Relay.round_url(v1, "ab", 2 ** 64 - 1) == "https://r/ab/public/18446744073709551615"
    assert_raise FunctionClauseError, fn -> Relay.round_url(v1, "ab", 2 ** 64) end
    assert_raise FunctionClauseError, fn -> Relay.round_url(v1, "ab", 0) end
  end

  property "an accepted relay URL keeps every appended path in the path" do
    check all base <- member_of(@accepted),
              suffix <- string(:printable, max_length: 8),
              api <- member_of([:v1, :v2]),
              round <- integer(1..(2 ** 64 - 1)) do
      with {:ok, relay} <- Relay.new({base <> suffix, api}) do
        for {url, tail} <- [
              {Relay.round_url(relay, "ab", round),
               if(api == :v2, do: "/rounds/#{round}", else: "/public/#{round}")},
              {Relay.info_url(relay, "ab"), "/info"}
            ] do
          uri = URI.parse(url)
          assert uri.host not in [nil, ""]
          assert uri.query == nil and uri.fragment == nil and uri.userinfo == nil
          assert String.ends_with?(uri.path, tail)
        end
      end
    end
  end
end
