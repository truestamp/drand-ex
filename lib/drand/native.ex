defmodule Drand.Native do
  @moduledoc false
  # BLS12-381 pairing check over blst (native/drand_nif). Use Drand.Verify,
  # which builds the message and picks the group and tag from the scheme.
  #
  # verify/5 takes the group the signature is on (:g1 or :g2; the public key
  # is on the other one), the hash-to-curve tag, the public key, the message
  # and the signature. Keys and signatures must be in the canonical compressed
  # encoding: 48 bytes for a G1 point, 96 bytes for a G2 point. The result:
  #
  #   :ok                            the signature is valid
  #   {:error, :bad_group}           the group is any other atom
  #   {:error, :bad_public_key}      the key is not a compressed point in its
  #                                  group, or is the identity
  #   {:error, :bad_signature}       likewise for the signature
  #   {:error, :verification_failed} both are well formed but do not verify
  #
  # A non-atom group or a non-binary argument raises ArgumentError.

  use Rustler, otp_app: :drand, crate: "drand_nif", mode: :release

  @spec verify(atom(), binary(), binary(), binary(), binary()) ::
          :ok | {:error, :bad_group | :bad_public_key | :bad_signature | :verification_failed}
  def verify(_signature_group, _dst, _public_key, _message, _signature),
    do: :erlang.nif_error(:nif_not_loaded)
end
