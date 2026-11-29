defmodule Drand.Beacon do
  @moduledoc """
  One round of a drand chain.

  `signature` is the threshold BLS signature the network produced for the
  round. `previous_signature` is the prior round's signature, present only on
  chained schemes; round 1 of a chained chain carries the chain's 32-byte
  genesis seed there instead. `randomness` is always `SHA-256(signature)`; the v2 API no
  longer sends it, so `from_map/1` derives it, and checks it when a relay does
  send one.

  A beacon built by `from_map/1` is well formed but not verified. Use
  `Drand.Verify.verify/2`, or fetch through `Drand.get/2` and
  `Drand.latest/2`, which verify every round they return.

  Binary fields hold raw bytes, not hex. A round is an unsigned 64-bit
  integer in drand's protocol, so `round` is in `1..2^64-1`; `from_map/1`
  rejects anything else, and so does verification, since a larger number
  would be signed as its value modulo 2^64 and pass for an older round.
  """

  alias Drand.Codec

  @enforce_keys [:round, :signature, :randomness]
  defstruct [:round, :signature, :randomness, previous_signature: nil]

  @typedoc "A round number: drand rounds are unsigned 64-bit integers, from 1."
  @type round :: 1..18_446_744_073_709_551_615

  @type t :: %__MODULE__{
          round: round(),
          signature: binary(),
          previous_signature: binary() | nil,
          randomness: <<_::256>>
        }

  @type error :: {:invalid_field, atom()} | :randomness_mismatch

  @doc """
  Builds a beacon from a relay's JSON (v1 or v2; the round fields are the same).

  The round must be an integer in `1..2^64-1`. Signature sizes depend on the
  chain's scheme, so `Drand.Verify.verify/2` checks them, not this function.
  """
  @spec from_map(map()) :: {:ok, t()} | {:error, error()}
  def from_map(map) when is_map(map) do
    with {:ok, round} <- Codec.round(map["round"], :round),
         {:ok, signature} <- Codec.hex(map["signature"], :signature),
         {:ok, previous} <- previous_signature(map["previous_signature"]),
         randomness = randomness(signature),
         :ok <- check_randomness(map["randomness"], randomness) do
      {:ok,
       %__MODULE__{
         round: round,
         signature: signature,
         previous_signature: previous,
         randomness: randomness
       }}
    end
  end

  def from_map(_other), do: {:error, {:invalid_field, :beacon}}

  @doc """
  The randomness a signature yields: its SHA-256 digest.

      iex> Drand.Beacon.randomness(<<1, 2, 3>>) == :crypto.hash(:sha256, <<1, 2, 3>>)
      true
  """
  @spec randomness(binary()) :: <<_::256>>
  def randomness(signature) when is_binary(signature), do: :crypto.hash(:sha256, signature)

  @doc "Encodes a beacon in the v1 API's JSON shape (which includes `randomness`)."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = beacon) do
    map = %{
      "round" => beacon.round,
      "signature" => Codec.encode(beacon.signature),
      "randomness" => Codec.encode(beacon.randomness)
    }

    case beacon.previous_signature do
      nil -> map
      previous -> Map.put(map, "previous_signature", Codec.encode(previous))
    end
  end

  # Some relays send an empty string where an unchained round has no previous
  # signature.
  defp previous_signature(nil), do: {:ok, nil}
  defp previous_signature(""), do: {:ok, nil}
  defp previous_signature(hex), do: Codec.hex(hex, :previous_signature)

  defp check_randomness(nil, _derived), do: :ok

  defp check_randomness(hex, derived) do
    case Codec.hex(hex, :randomness) do
      {:ok, ^derived} -> :ok
      {:ok, _other} -> {:error, :randomness_mismatch}
      {:error, _} = error -> error
    end
  end
end
