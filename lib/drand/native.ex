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

  #
  # Loading. A Hex package ships checksum-Elixir.Drand.Native.exs, so the NIF
  # for this platform is downloaded from the GitHub release of this version
  # and checked against it (see RELEASING.md). Without that file (a GitHub or
  # path dependency, or this repository) or with DRAND_BUILD=1, it is built
  # from source by Rustler, which needs Rust 1.85+ and a C compiler.

  version = Mix.Project.config()[:version]
  checksum? = File.exists?(Path.expand("../../checksum-Elixir.Drand.Native.exs", __DIR__))

  use RustlerPrecompiled,
    otp_app: :drand,
    crate: "drand_nif",
    mode: :release,
    version: version,
    base_url: "https://github.com/truestamp/drand-ex/releases/download/v#{version}",
    force_build: System.get_env("DRAND_BUILD") in ["1", "true"] or not checksum?,
    nif_versions: ["2.15"],
    targets: ~w(
      aarch64-apple-darwin
      x86_64-apple-darwin
      aarch64-unknown-linux-gnu
      x86_64-unknown-linux-gnu
      aarch64-unknown-linux-musl
      x86_64-unknown-linux-musl
      arm-unknown-linux-gnueabihf
      riscv64gc-unknown-linux-gnu
      x86_64-pc-windows-gnu
      x86_64-pc-windows-msvc
    )

  @spec verify(atom(), binary(), binary(), binary(), binary()) ::
          :ok | {:error, :bad_group | :bad_public_key | :bad_signature | :verification_failed}
  def verify(_signature_group, _dst, _public_key, _message, _signature),
    do: :erlang.nif_error(:nif_not_loaded)
end
