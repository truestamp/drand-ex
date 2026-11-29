//! BLS12-381 signature verification for drand, over `blst`.
//!
//! One NIF, `verify/5`. The caller picks which group the signature is on and
//! passes the domain separation tag, the public key, the message and the
//! signature, all as raw bytes. `Drand.Scheme` owns the mapping from a drand
//! scheme to those parameters, so this crate holds no drand knowledge beyond
//! the curve.
//!
//! Keys and signatures are accepted only in the canonical compressed
//! encoding that drand publishes: 48 bytes for a G1 point and 96 bytes for a
//! G2 point. drand derives a round's randomness by hashing the signature
//! bytes, so if a second encoding of the same point verified, a relay could
//! serve a genuine signature with a randomness no drand node ever produced.
//!
//! A pairing check costs around a millisecond, past the budget for a normal
//! scheduler, so the NIF runs on a dirty CPU scheduler.
//!
//! The decoding and verification logic returns a plain [`Reason`] and never
//! touches the BEAM, so `cargo test` can exercise it directly. Reasons become
//! atoms only in the NIF function itself.

use blst::BLST_ERROR;
use rustler::{Atom, Binary, Error, NifResult};

mod atoms {
    rustler::atoms! {
        ok,
        g1,
        g2,
        bad_group,
        bad_public_key,
        bad_signature,
        verification_failed,
    }
}

/// The group the signature is on. The public key is on the other one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Group {
    G1,
    G2,
}

/// Why a verification failed. Each variant maps to one error atom.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Reason {
    /// The group was neither `:g1` nor `:g2`.
    BadGroup,
    /// The key is not the canonical compressed encoding of a point in its
    /// group other than the identity.
    BadPublicKey,
    /// The signature is not the canonical compressed encoding of a point in
    /// its group other than the identity.
    BadSignature,
    /// The key and signature are well formed, but the pairing check failed.
    VerificationFailed,
}

impl Reason {
    fn atom(self) -> Atom {
        match self {
            Reason::BadGroup => atoms::bad_group(),
            Reason::BadPublicKey => atoms::bad_public_key(),
            Reason::BadSignature => atoms::bad_signature(),
            Reason::VerificationFailed => atoms::verification_failed(),
        }
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn verify(
    signature_group: Atom,
    dst: Binary,
    public_key: Binary,
    message: Binary,
    signature: Binary,
) -> NifResult<Atom> {
    group(signature_group)
        .and_then(|group| verify_signature(group, &dst, &public_key, &message, &signature))
        .map(|()| atoms::ok())
        .map_err(|reason| Error::Term(Box::new(reason.atom())))
}

fn group(atom: Atom) -> Result<Group, Reason> {
    if atom == atoms::g1() {
        Ok(Group::G1)
    } else if atom == atoms::g2() {
        Ok(Group::G2)
    } else {
        Err(Reason::BadGroup)
    }
}

fn verify_signature(
    group: Group,
    dst: &[u8],
    public_key: &[u8],
    message: &[u8],
    signature: &[u8],
) -> Result<(), Reason> {
    match group {
        Group::G1 => verify_g1(dst, public_key, message, signature),
        Group::G2 => verify_g2(dst, public_key, message, signature),
    }
}

// The two functions below differ only in the blst module: min_sig puts the
// signature on G1 (48 bytes) and the key on G2 (96 bytes), min_pk the reverse.
//
// `uncompress` accepts only the compressed form: the exact compressed length
// with the compression flag set, and an x coordinate below the field modulus.
// It does not check the subgroup, so `validate` follows it: for keys it
// rejects the identity and points outside the group, and `validate(true)`
// does the same for signatures. The identity signature could never verify
// against a valid key, so rejecting it early only makes the reason exact.
//
// `verify(true, ..)` repeats the signature group check inside the pairing.
// It is redundant after `validate`, and is kept as a second guard: without
// any group check, a genuine signature plus a small-order point verifies.

fn verify_g1(
    dst: &[u8],
    public_key: &[u8],
    message: &[u8],
    signature: &[u8],
) -> Result<(), Reason> {
    use blst::min_sig::{PublicKey, Signature};

    let pk = PublicKey::uncompress(public_key)
        .and_then(|pk| pk.validate().map(|()| pk))
        .map_err(|_| Reason::BadPublicKey)?;
    let sig = Signature::uncompress(signature)
        .and_then(|sig| sig.validate(true).map(|()| sig))
        .map_err(|_| Reason::BadSignature)?;
    pairing_result(sig.verify(true, message, dst, &[], &pk, false))
}

fn verify_g2(
    dst: &[u8],
    public_key: &[u8],
    message: &[u8],
    signature: &[u8],
) -> Result<(), Reason> {
    use blst::min_pk::{PublicKey, Signature};

    let pk = PublicKey::uncompress(public_key)
        .and_then(|pk| pk.validate().map(|()| pk))
        .map_err(|_| Reason::BadPublicKey)?;
    let sig = Signature::uncompress(signature)
        .and_then(|sig| sig.validate(true).map(|()| sig))
        .map_err(|_| Reason::BadSignature)?;
    pairing_result(sig.verify(true, message, dst, &[], &pk, false))
}

// blst's verify returns only BLST_SUCCESS or BLST_VERIFY_FAIL here: decoding
// and group errors were all caught above.
fn pairing_result(err: BLST_ERROR) -> Result<(), Reason> {
    match err {
        BLST_ERROR::BLST_SUCCESS => Ok(()),
        _ => Err(Reason::VerificationFailed),
    }
}

rustler::init!("Elixir.Drand.Native");

#[cfg(test)]
mod tests;
