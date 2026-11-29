defmodule Drand.ChainInfo do
  @moduledoc """
  The parameters of a drand chain: its public key, its timing, its scheme,
  and the chain hash that commits to them.

  Chain info is the root of trust. Every round is verified against its public
  key, so a client must get it from somewhere it trusts: pinned in code (see
  `Drand.Chains`), or fetched from a relay and checked against a chain hash
  pinned in code (`Drand.Client.new/1` with `:chain_hash`).

  ## The chain hash

  A chain's hash is the SHA-256 digest of:

      uint32_be(period) <> int64_be(genesis_time) <> public_key <> genesis_seed

  followed by the beacon ID for any chain whose ID is not `"default"`.
  `from_map/1` recomputes it and rejects info whose declared hash does not
  match, so a relay cannot pair a pinned chain hash with another public key.

  ## Fields

  Binary fields hold raw bytes, not hex. `period` is in seconds, and
  `genesis_time` is Unix seconds.
  """

  alias Drand.Codec

  @enforce_keys [:public_key, :period, :genesis_time, :genesis_seed, :chain_hash, :scheme]
  defstruct [
    :public_key,
    :period,
    :genesis_time,
    :genesis_seed,
    :chain_hash,
    :scheme,
    beacon_id: "default"
  ]

  @type t :: %__MODULE__{
          public_key: binary(),
          period: pos_integer(),
          genesis_time: integer(),
          genesis_seed: binary(),
          chain_hash: <<_::256>>,
          scheme: String.t(),
          beacon_id: String.t()
        }

  @type error ::
          {:invalid_field, atom()}
          | {:chain_hash_mismatch, expected: binary(), computed: binary()}

  # Relays that predate scheme IDs only ran the original chained scheme.
  @default_scheme "pedersen-bls-chained"

  @doc """
  Builds chain info from a relay's JSON, in either API version's shape.

  - v2 (`/v2/chains/<hash>/info`): `public_key`, `period`, `genesis_time`,
    `genesis_seed`, `chain_hash`, `scheme`, `beacon_id`
  - v1 (`/<hash>/info`): `public_key`, `period`, `genesis_time`, `groupHash`,
    `hash`, `schemeID`, `metadata.beaconID`

  The declared chain hash must match the one computed from the other fields.
  """
  @spec from_map(map()) :: {:ok, t()} | {:error, error()}
  def from_map(map) when is_map(map) do
    with {:ok, public_key} <- Codec.hex(map["public_key"], :public_key),
         {:ok, period} <- Codec.pos_integer(map["period"], :period),
         {:ok, genesis_time} <- Codec.integer(map["genesis_time"], :genesis_time),
         {:ok, genesis_seed} <- Codec.hex(map["genesis_seed"] || map["groupHash"], :genesis_seed),
         {:ok, declared} <- Codec.hex(map["chain_hash"] || map["hash"], :chain_hash),
         {:ok, scheme} <-
           optional_string(map["scheme"] || map["schemeID"], @default_scheme, :scheme),
         {:ok, beacon_id} <- optional_string(beacon_id(map), "default", :beacon_id) do
      info = %__MODULE__{
        public_key: public_key,
        period: period,
        genesis_time: genesis_time,
        genesis_seed: genesis_seed,
        chain_hash: declared,
        scheme: scheme,
        beacon_id: beacon_id
      }

      check_hash(info)
    end
  end

  def from_map(_other), do: {:error, {:invalid_field, :chain_info}}

  @doc "Computes the chain hash from the other fields (see the moduledoc)."
  @spec hash(t()) :: <<_::256>>
  def hash(%__MODULE__{} = info) do
    id = if info.beacon_id in ["", "default"], do: "", else: info.beacon_id

    :crypto.hash(
      :sha256,
      <<info.period::unsigned-big-32, info.genesis_time::signed-big-64>> <>
        info.public_key <> info.genesis_seed <> id
    )
  end

  @doc """
  Checks that the chain hash in `info` is the one its fields commit to.
  Returns the info unchanged when it is.
  """
  @spec check_hash(t()) :: {:ok, t()} | {:error, error()}
  def check_hash(%__MODULE__{chain_hash: declared} = info) do
    case hash(info) do
      ^declared -> {:ok, info}
      computed -> {:error, {:chain_hash_mismatch, expected: declared, computed: computed}}
    end
  end

  @doc "The chain hash as lowercase hex, the form relay URLs use."
  @spec hex_hash(t()) :: String.t()
  def hex_hash(%__MODULE__{chain_hash: hash}), do: Codec.encode(hash)

  @doc "Encodes chain info in the v2 API's JSON shape, with hex binaries."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = info) do
    %{
      "public_key" => Codec.encode(info.public_key),
      "period" => info.period,
      "genesis_time" => info.genesis_time,
      "genesis_seed" => Codec.encode(info.genesis_seed),
      "chain_hash" => Codec.encode(info.chain_hash),
      "scheme" => info.scheme,
      "beacon_id" => info.beacon_id
    }
  end

  defp beacon_id(%{"beacon_id" => id}), do: id
  defp beacon_id(%{"metadata" => %{"beaconID" => id}}), do: id
  defp beacon_id(_map), do: nil

  defp optional_string(nil, default, _field), do: {:ok, default}
  defp optional_string(value, _default, field), do: Codec.string(value, field)
end
