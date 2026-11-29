defmodule Drand.Verify do
  @moduledoc """
  Verifies drand rounds against a chain's public key.

  `verify/2` checks one beacon: that its randomness is the hash of its
  signature, and that the signature is the chain's BLS signature over the
  round's message (see `Drand.Scheme`). `verify_chain/2` also checks, on a
  chained scheme, that consecutive rounds link: each round's
  `previous_signature` is the signature of the round before it.

  Sizes are checked before anything is hashed or handed to the pairing check:
  the public key and signature must be compressed points of the scheme's
  groups (`Drand.Scheme.public_key_size/1`, `Drand.Scheme.signature_size/1`),
  and the round must be in `1..2^64-1`. A beacon from storage or another
  untrusted source may hold any term in any field; `verify/2` returns an
  error for it rather than raising.
  """

  alias Drand.{Beacon, ChainInfo, Native, Scheme}

  @type reason ::
          {:unsupported_scheme, term()}
          | :invalid_round
          | :missing_previous_signature
          | :bad_previous_signature
          | :unexpected_previous_signature
          | :randomness_mismatch
          | :bad_public_key
          | :bad_signature
          | :verification_failed

  @doc """
  Verifies one beacon against chain info. Returns `:ok` or `{:error, reason}`.

  The checks run cheapest first, and the first failure is the reason:

  - `{:unsupported_scheme, id}` - the chain's scheme is not one this library
    verifies
  - `:bad_public_key` - the chain's key is not `Drand.Scheme.public_key_size/1`
    bytes, or not a valid compressed point
  - `:bad_signature` - likewise for the beacon's signature
  - `:invalid_round` - the round is not an integer in `1..2^64-1`
  - `:missing_previous_signature`, `:bad_previous_signature`,
    `:unexpected_previous_signature` - see `Drand.Scheme.message/3`
  - `:randomness_mismatch` - the randomness is not `SHA-256(signature)`
  - `:verification_failed` - everything is well formed, but the signature is
    not the chain's signature over this round
  """
  @spec verify(ChainInfo.t(), Beacon.t()) :: :ok | {:error, reason()}
  def verify(%ChainInfo{} = info, %Beacon{} = beacon) do
    with {:ok, scheme} <- Scheme.fetch(info.scheme),
         :ok <- check_size(info.public_key, Scheme.public_key_size(scheme), :bad_public_key),
         :ok <- check_size(beacon.signature, Scheme.signature_size(scheme), :bad_signature),
         {:ok, message} <- Scheme.message(scheme, beacon.round, beacon.previous_signature),
         :ok <- check_randomness(beacon) do
      Native.verify(
        scheme.signature_group,
        scheme.dst,
        info.public_key,
        message,
        beacon.signature
      )
    end
  end

  @doc """
  Verifies a list of beacons, and on a chained scheme checks that each pair
  of consecutive rounds links. The list must be in strictly ascending round
  order, so a repeated round is out of order; rounds need not be contiguous,
  and links are only checked between rounds that are.

  Returns `:ok` or `{:error, {round, reason}}` for the first beacon that fails,
  where `reason` is a `t:reason/0`, `:out_of_order` or `:broken_chain`.
  """
  @spec verify_chain(ChainInfo.t(), [Beacon.t()]) ::
          :ok | {:error, {pos_integer(), reason() | :broken_chain | :out_of_order}}
  def verify_chain(%ChainInfo{} = info, beacons) when is_list(beacons) do
    beacons
    |> Enum.reduce_while(nil, fn beacon, previous ->
      case check_one(info, beacon, previous) do
        :ok -> {:cont, beacon}
        {:error, reason} -> {:halt, {:error, {beacon.round, reason}}}
      end
    end)
    |> case do
      {:error, _} = error -> error
      _last -> :ok
    end
  end

  defp check_one(info, beacon, previous) do
    with :ok <- check_order(beacon, previous),
         :ok <- check_link(beacon, previous) do
      verify(info, beacon)
    end
  end

  defp check_order(_beacon, nil), do: :ok
  defp check_order(%{round: r}, %{round: p}) when r > p, do: :ok
  defp check_order(_beacon, _previous), do: {:error, :out_of_order}

  # Only a chained round carries previous_signature, so an unchained chain
  # never reaches the comparison.
  defp check_link(%{round: r, previous_signature: link}, %{round: p, signature: sig})
       when r == p + 1 and is_binary(link) do
    if link == sig, do: :ok, else: {:error, :broken_chain}
  end

  defp check_link(_beacon, _previous), do: :ok

  defp check_size(bytes, size, _reason) when is_binary(bytes) and byte_size(bytes) == size,
    do: :ok

  defp check_size(_bytes, _size, reason), do: {:error, reason}

  # Runs after check_size, so the signature is a binary of the right size.
  defp check_randomness(%Beacon{signature: signature, randomness: randomness}) do
    if Beacon.randomness(signature) == randomness, do: :ok, else: {:error, :randomness_mismatch}
  end
end
