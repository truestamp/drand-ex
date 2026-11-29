defmodule Drand.Scheme do
  @moduledoc """
  The drand signature schemes and what verifying each one takes.

  A drand chain names its scheme in its chain info. The scheme fixes which
  BLS12-381 group the signatures are on, the hash-to-curve domain separation
  tag, and how a round becomes the signed message:

  | Scheme ID | Signature | Public key | Message | Used by |
  |---|---|---|---|---|
  | `pedersen-bls-chained` | G2, 96 bytes | G1, 48 bytes | `SHA-256(previous_signature <> round)` | mainnet `default` (30s) |
  | `pedersen-bls-unchained` | G2, 96 bytes | G1, 48 bytes | `SHA-256(round)` | retired `fastnet` |
  | `bls-unchained-on-g1` | G1, 48 bytes | G2, 96 bytes | `SHA-256(round)` | early testnets |
  | `bls-unchained-g1-rfc9380` | G1, 48 bytes | G2, 96 bytes | `SHA-256(round)` | mainnet `quicknet` (3s) |

  `round` is the round number as an unsigned 64-bit big-endian integer, so
  only rounds in `1..2^64-1` have a message; `message/3` refuses any other.

  `bls-unchained-on-g1` hashes to G1 with the tag meant for G2, which is not
  what RFC 9380 prescribes; `bls-unchained-g1-rfc9380` replaced it. Both are
  supported because both verify real beacons.

  `bls-bn254-unchained-on-g1` (`evmnet`) is on the BN254 curve, not
  BLS12-381, and is not supported: `fetch/1` returns
  `{:error, {:unsupported_scheme, "bls-bn254-unchained-on-g1"}}`.
  """

  import Drand.Codec, only: [is_round: 1]

  @g1_tag "BLS_SIG_BLS12381G1_XMD:SHA-256_SSWU_RO_NUL_"
  @g2_tag "BLS_SIG_BLS12381G2_XMD:SHA-256_SSWU_RO_NUL_"

  @enforce_keys [:id, :signature_group, :dst, :chained]
  defstruct [:id, :signature_group, :dst, :chained]

  @typedoc """
  A supported scheme.

  - `:id` - the scheme ID as chain info carries it
  - `:signature_group` - `:g1` or `:g2`; the public key is on the other group
  - `:dst` - the hash-to-curve domain separation tag
  - `:chained` - whether each message includes the previous round's signature
  """
  @type t :: %__MODULE__{
          id: String.t(),
          signature_group: :g1 | :g2,
          dst: binary(),
          chained: boolean()
        }

  @schemes %{
    "pedersen-bls-chained" => %{signature_group: :g2, dst: @g2_tag, chained: true},
    "pedersen-bls-unchained" => %{signature_group: :g2, dst: @g2_tag, chained: false},
    "bls-unchained-on-g1" => %{signature_group: :g1, dst: @g2_tag, chained: false},
    "bls-unchained-g1-rfc9380" => %{signature_group: :g1, dst: @g1_tag, chained: false}
  }

  @doc """
  Returns the scheme for a scheme ID.

      iex> {:ok, scheme} = Drand.Scheme.fetch("bls-unchained-g1-rfc9380")
      iex> {scheme.signature_group, scheme.chained}
      {:g1, false}

      iex> Drand.Scheme.fetch("bls-bn254-unchained-on-g1")
      {:error, {:unsupported_scheme, "bls-bn254-unchained-on-g1"}}
  """
  @spec fetch(term()) :: {:ok, t()} | {:error, {:unsupported_scheme, term()}}
  def fetch(id) when is_binary(id) do
    case Map.fetch(@schemes, id) do
      {:ok, params} -> {:ok, struct!(__MODULE__, Map.put(params, :id, id))}
      :error -> {:error, {:unsupported_scheme, id}}
    end
  end

  def fetch(other), do: {:error, {:unsupported_scheme, other}}

  @doc "The scheme IDs this library can verify, sorted."
  @spec supported() :: [String.t()]
  def supported, do: @schemes |> Map.keys() |> Enum.sort()

  @doc """
  The size in bytes of a signature in this scheme: a compressed point on its
  signature group, 48 bytes on G1 and 96 on G2.

      iex> {:ok, scheme} = Drand.Scheme.fetch("bls-unchained-g1-rfc9380")
      iex> Drand.Scheme.signature_size(scheme)
      48
  """
  @spec signature_size(t()) :: 48 | 96
  def signature_size(%__MODULE__{signature_group: group}), do: point_size(group)

  @doc """
  The size in bytes of a public key in this scheme: a compressed point on the
  group the signatures are not on.

      iex> {:ok, scheme} = Drand.Scheme.fetch("pedersen-bls-chained")
      iex> Drand.Scheme.public_key_size(scheme)
      48
  """
  @spec public_key_size(t()) :: 48 | 96
  def public_key_size(%__MODULE__{signature_group: :g1}), do: point_size(:g2)
  def public_key_size(%__MODULE__{signature_group: :g2}), do: point_size(:g1)

  defp point_size(:g1), do: 48
  defp point_size(:g2), do: 96

  @doc """
  The message signed for `round`: the SHA-256 digest of the round as a
  64-bit big-endian integer, prefixed by the previous signature in a chained
  scheme.

  A chained scheme needs the previous signature, and an unchained one takes
  none: passing one is an error rather than ignored, so a beacon from one kind
  of chain is never accepted as the other. A chained scheme's previous
  signature must be one of its signatures (`signature_size/1` bytes), except
  on round 1, which links to the chain's 32-byte genesis seed; any other size
  gives `{:error, :bad_previous_signature}`.

  A round outside `1..2^64-1`, or one that is not an integer, gives
  `{:error, :invalid_round}`: encoding it in 64 bits would sign an older
  round's message.

      iex> {:ok, scheme} = Drand.Scheme.fetch("bls-unchained-g1-rfc9380")
      iex> {:ok, message} = Drand.Scheme.message(scheme, 1, nil)
      iex> message == :crypto.hash(:sha256, <<1::unsigned-big-64>>)
      true
  """
  @spec message(t(), Drand.Beacon.round(), binary() | nil) ::
          {:ok, binary()}
          | {:error,
             :invalid_round
             | :missing_previous_signature
             | :bad_previous_signature
             | :unexpected_previous_signature}
  def message(%__MODULE__{}, round, _previous_signature) when not is_round(round),
    do: {:error, :invalid_round}

  def message(%__MODULE__{chained: true}, _round, nil), do: {:error, :missing_previous_signature}

  def message(%__MODULE__{chained: true} = scheme, round, previous_signature) do
    if is_binary(previous_signature) and
         byte_size(previous_signature) == previous_size(scheme, round) do
      {:ok, :crypto.hash(:sha256, previous_signature <> <<round::unsigned-big-64>>)}
    else
      {:error, :bad_previous_signature}
    end
  end

  def message(%__MODULE__{chained: false}, round, nil) do
    {:ok, :crypto.hash(:sha256, <<round::unsigned-big-64>>)}
  end

  def message(%__MODULE__{chained: false}, _round, _previous_signature),
    do: {:error, :unexpected_previous_signature}

  # Round 1 links to the genesis seed, a SHA-256 digest; later rounds link to
  # the signature of the round before.
  @genesis_seed_size 32
  defp previous_size(_scheme, 1), do: @genesis_seed_size
  defp previous_size(scheme, _round), do: signature_size(scheme)
end
