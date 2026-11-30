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

  The preimage has no length prefixes and fixed-width integers, so
  `check_hash/1` (which `from_map/1` runs) first checks that every field fits
  it: `period` in `1..2^32-1`, `genesis_time` a signed 64-bit integer,
  `genesis_seed` and `chain_hash` 32 bytes each, and, for a scheme this
  library supports, a public key of `Drand.Scheme.public_key_size/1` bytes.
  Without these checks a relay could add 2^32 to the period, or move bytes
  from the seed into the key, and still match a pinned chain hash.

  The scheme is not part of the hash. `Drand.Client.new/1` with a
  `:chain_hash` of one of the chains in `Drand.Chains` uses the pinned info
  outright; for any other chain, the scheme is whatever the relay says, so
  pin the whole chain info (`:chain`) where that matters.

  ## Fields

  Binary fields hold raw bytes, not hex. `period` is in seconds, and
  `genesis_time` is Unix seconds.
  """

  import Drand.Codec, only: [is_period: 1, is_genesis_time: 1]

  alias Drand.{Codec, Scheme}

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
          period: 1..4_294_967_295,
          genesis_time: -9_223_372_036_854_775_808..9_223_372_036_854_775_807,
          genesis_seed: <<_::256>>,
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

  Every field must fit the chain hash (see the moduledoc), and the declared
  chain hash must match the one computed from the other fields. Info naming a
  scheme this library cannot verify, such as `evmnet`'s, still parses, so its
  timing can be used; `Drand.Client.new/1` refuses it.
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

  @doc """
  Computes the chain hash from the other fields (see the moduledoc).

  Raises `ArgumentError` when `period` or `genesis_time` is outside the range
  the hash encodes, or `public_key`, `genesis_seed` or `beacon_id` is not a
  binary, rather than hashing a truncated value. `check_hash/1` returns an
  error for these instead.
  """
  @spec hash(t()) :: <<_::256>>
  def hash(%__MODULE__{period: period, genesis_time: genesis_time} = info)
      when is_period(period) and is_genesis_time(genesis_time) and is_binary(info.public_key) and
             is_binary(info.genesis_seed) and is_binary(info.beacon_id) do
    id = if info.beacon_id in ["", "default"], do: "", else: info.beacon_id

    :crypto.hash(
      :sha256,
      <<period::unsigned-big-32, genesis_time::signed-big-64>> <>
        info.public_key <> info.genesis_seed <> id
    )
  end

  def hash(%__MODULE__{}) do
    raise ArgumentError,
          "cannot hash chain info: period must be in 1..2^32-1, genesis_time a signed " <>
            "64-bit integer, and public_key, genesis_seed and beacon_id binaries"
  end

  @doc """
  Checks that every field of `info` fits the chain hash (see the moduledoc)
  and that the chain hash in `info` is the one its fields commit to. Returns
  the info unchanged when it is.
  """
  @spec check_hash(t()) :: {:ok, t()} | {:error, error()}
  def check_hash(%__MODULE__{chain_hash: declared} = info) do
    with :ok <- check_fields(info) do
      case hash(info) do
        ^declared -> {:ok, info}
        computed -> {:error, {:chain_hash_mismatch, expected: declared, computed: computed}}
      end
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

  @digest_size 32

  # Reports the first field, in hash order, that does not fit.
  defp check_fields(info) do
    checks = [
      period: period?(info.period),
      genesis_time: genesis_time?(info.genesis_time),
      public_key: public_key_fits?(info.public_key, info.scheme),
      genesis_seed: digest?(info.genesis_seed),
      chain_hash: digest?(info.chain_hash),
      scheme: is_binary(info.scheme) and info.scheme != "",
      beacon_id: is_binary(info.beacon_id)
    ]

    case Enum.find(checks, fn {_field, fits?} -> not fits? end) do
      nil -> :ok
      {field, false} -> {:error, {:invalid_field, field}}
    end
  end

  defp digest?(bytes), do: is_binary(bytes) and byte_size(bytes) == @digest_size

  # The guards are used only in guards: called as plain expressions, they
  # expand to code that OTP 27's cover cannot instrument.
  defp period?(value) when is_period(value), do: true
  defp period?(_value), do: false

  defp genesis_time?(value) when is_genesis_time(value), do: true
  defp genesis_time?(_value), do: false

  # The key size is known only for a supported scheme. Any other scheme's
  # info still parses, so that its timing is usable; it cannot verify rounds.
  defp public_key_fits?(key, _scheme) when not is_binary(key), do: false

  defp public_key_fits?(key, scheme) do
    case Scheme.fetch(scheme) do
      {:ok, scheme} -> byte_size(key) == Scheme.public_key_size(scheme)
      {:error, _} -> true
    end
  end

  defp beacon_id(%{"beacon_id" => id}), do: id
  defp beacon_id(%{"metadata" => %{"beaconID" => id}}), do: id
  defp beacon_id(_map), do: nil

  defp optional_string(nil, default, _field), do: {:ok, default}
  defp optional_string(value, _default, field), do: Codec.string(value, field)
end
