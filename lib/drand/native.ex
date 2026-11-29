defmodule Drand.Native do
  @moduledoc false
  # BLS12-381 pairing check over blst (native/drand_nif). Use Drand.Verify,
  # which builds the message and picks the group and tag from the scheme.

  use Rustler, otp_app: :drand, crate: "drand_nif", mode: :release

  @spec verify(:g1 | :g2, binary(), binary(), binary(), binary()) ::
          :ok | {:error, :bad_group | :bad_public_key | :bad_signature | :verification_failed}
  def verify(_signature_group, _dst, _public_key, _message, _signature),
    do: :erlang.nif_error(:nif_not_loaded)
end
