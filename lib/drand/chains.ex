defmodule Drand.Chains do
  @moduledoc """
  Pinned chain info and relays for the League of Entropy's public chains.

  These values are compiled in, and each chain hash is recomputed from its
  fields at compile time, so passing one of these as `:chain` to
  `Drand.Client.new/1` trusts this file rather than whatever a relay serves.

  | Function | Beacon ID | Scheme | Period |
  |---|---|---|---|
  | `quicknet/0` | `quicknet` | `bls-unchained-g1-rfc9380` | 3s |
  | `default/0` | `default` | `pedersen-bls-chained` | 30s |
  | `testnet_quicknet/0` | `quicknet-t` | `bls-unchained-g1-rfc9380` | 3s |
  | `testnet_default/0` | `default` (testnet) | `pedersen-bls-chained` | 25s |

  `evmnet` is not listed: it uses the BN254 curve, which this library cannot
  verify (see `Drand.Scheme`).
  """

  alias Drand.{ChainInfo, Relay}

  build = fn map ->
    case ChainInfo.from_map(map) do
      {:ok, info} -> info
      {:error, reason} -> raise CompileError, description: "bad pinned chain: #{inspect(reason)}"
    end
  end

  @quicknet build.(%{
              "public_key" =>
                "83cf0f2896adee7eb8b5f01fcad3912212c437e0073e911fb90022d3e760183c" <>
                  "8c4b450b6a0a6c3ac6a5776a2d1064510d1fec758c921cc22b0e17e63aaf4bcb" <>
                  "5ed66304de9cf809bd274ca73bab4af5a6e9c76a4bc09e76eae8991ef5ece45a",
              "period" => 3,
              "genesis_time" => 1_692_803_367,
              "genesis_seed" =>
                "f477d5c89f21a17c863a7f937c6a6d15859414d2be09cd448d4279af331c5d3e",
              "chain_hash" => "52db9ba70e0cc0f6eaf7803dd07447a1f5477735fd3f661792ba94600c84e971",
              "scheme" => "bls-unchained-g1-rfc9380",
              "beacon_id" => "quicknet"
            })

  @default build.(%{
             "public_key" =>
               "868f005eb8e6e4ca0a47c8a77ceaa5309a47978a7c71bc5cce96366b5d7a5699" <>
                 "37c529eeda66c7293784a9402801af31",
             "period" => 30,
             "genesis_time" => 1_595_431_050,
             "genesis_seed" => "176f93498eac9ca337150b46d21dd58673ea4e3581185f869672e59fa4cb390a",
             "chain_hash" => "8990e7a9aaed2ffed73dbd7092123d6f289930540d7651336225dc172e51b2ce",
             "scheme" => "pedersen-bls-chained",
             "beacon_id" => "default"
           })

  @testnet_quicknet build.(%{
                      "public_key" =>
                        "b15b65b46fb29104f6a4b5d1e11a8da6344463973d423661bb0804846a0ecd1e" <>
                          "f93c25057f1c0baab2ac53e56c662b66072f6d84ee791a3382bfb055afab1e6a" <>
                          "375538d8ffc451104ac971d2dc9b168e2d3246b0be2015969cbaac298f6502da",
                      "period" => 3,
                      "genesis_time" => 1_689_232_296,
                      "genesis_seed" =>
                        "40d49d910472d4adb1d67f65db8332f11b4284eecf05c05c5eacd5eef7d40e2d",
                      "chain_hash" =>
                        "cc9c398442737cbd141526600919edd69f1d6f9b4adb67e4d912fbc64341a9a5",
                      "scheme" => "bls-unchained-g1-rfc9380",
                      "beacon_id" => "quicknet-t"
                    })

  @testnet_default build.(%{
                     "public_key" =>
                       "922a2e93828ff83345bae533f5172669a26c02dc76d6bf59c80892e12ab1455c" <>
                         "229211886f35bb56af6d5bea981024df",
                     "period" => 25,
                     "genesis_time" => 1_590_445_175,
                     "genesis_seed" =>
                       "4dd408e5fdff9323c76a9b6f087ba8fdc5a6da907bd9217d9d10f2287d081957",
                     "chain_hash" =>
                       "84b2234fb34e835dccd048255d7ad3194b81af7d978c3bf157e3469592ae4e02",
                     "scheme" => "pedersen-bls-chained",
                     "beacon_id" => "default"
                   })

  @doc "Mainnet `quicknet`: unchained, a round every 3 seconds since 2023-08-23."
  @spec quicknet() :: ChainInfo.t()
  def quicknet, do: @quicknet

  @doc "Mainnet `default`: chained, a round every 30 seconds since 2020-07-22."
  @spec default() :: ChainInfo.t()
  def default, do: @default

  @doc "Testnet `quicknet-t`: unchained, every 3 seconds."
  @spec testnet_quicknet() :: ChainInfo.t()
  def testnet_quicknet, do: @testnet_quicknet

  @doc "The testnet's `default` chain: chained, every 25 seconds."
  @spec testnet_default() :: ChainInfo.t()
  def testnet_default, do: @testnet_default

  @doc """
  The pinned chain info whose chain hash is `hash` (32 raw bytes), if it is
  one of the chains above.

      iex> {:ok, info} = Drand.Chains.by_hash(Drand.Chains.quicknet().chain_hash)
      iex> info.beacon_id
      "quicknet"

      iex> Drand.Chains.by_hash(<<0::256>>)
      :error
  """
  @spec by_hash(binary()) :: {:ok, ChainInfo.t()} | :error
  def by_hash(hash) do
    case Enum.find(
           [@quicknet, @default, @testnet_quicknet, @testnet_default],
           &(&1.chain_hash == hash)
         ) do
      nil -> :error
      info -> {:ok, info}
    end
  end

  @doc """
  The public mainnet relays, in the order a client tries them: the three
  drand.sh relays over v2, then Cloudflare over v1.
  """
  @spec mainnet_relays() :: [Relay.t()]
  def mainnet_relays do
    [
      %Relay{url: "https://api.drand.sh", api: :v2},
      %Relay{url: "https://api2.drand.sh", api: :v2},
      %Relay{url: "https://api3.drand.sh", api: :v2},
      %Relay{url: "https://drand.cloudflare.com", api: :v1}
    ]
  end

  @doc "The public testnet relays, in the order a client tries them."
  @spec testnet_relays() :: [Relay.t()]
  def testnet_relays do
    [
      %Relay{url: "https://pl-us.testnet.drand.sh", api: :v2},
      %Relay{url: "https://pl-eu.testnet.drand.sh", api: :v2},
      %Relay{url: "https://testnet-api.drand.cloudflare.com", api: :v1}
    ]
  end
end
