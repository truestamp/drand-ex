defmodule Drand.Verify do
  @moduledoc """
  Verifies drand rounds against a chain's public key.

  `verify/2` checks one beacon: that its randomness is the hash of its
  signature, and that the signature is the chain's BLS signature over the
  round's message (see `Drand.Scheme`). `verify_chain/2` also checks, on a
  chained scheme, that consecutive rounds link: each round's
  `previous_signature` is the signature of the round before it.
  """

  alias Drand.{Beacon, ChainInfo, Native, Scheme}

  @type reason ::
          {:unsupported_scheme, String.t()}
          | :missing_previous_signature
          | :unexpected_previous_signature
          | :randomness_mismatch
          | :bad_public_key
          | :bad_signature
          | :verification_failed

  @doc """
  Verifies one beacon against chain info. Returns `:ok` or `{:error, reason}`.
  """
  @spec verify(ChainInfo.t(), Beacon.t()) :: :ok | {:error, reason()}
  def verify(%ChainInfo{} = info, %Beacon{} = beacon) do
    with {:ok, scheme} <- Scheme.fetch(info.scheme),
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
  of consecutive rounds links. The list must be in ascending round order;
  rounds need not be contiguous, and links are only checked between rounds
  that are.

  Returns `:ok` or `{:error, {round, reason}}` for the first beacon that fails,
  where `reason` is a `t:reason/0` or `:broken_chain`.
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

  defp check_randomness(%Beacon{signature: signature, randomness: randomness}) do
    if Beacon.randomness(signature) == randomness, do: :ok, else: {:error, :randomness_mismatch}
  end
end
