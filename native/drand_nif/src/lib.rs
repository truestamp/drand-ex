//! BLS12-381 signature verification for drand, over `blst`.
//!
//! One NIF, `verify/5`. The caller picks which group the signature is on and
//! passes the domain separation tag, the public key, the message and the
//! signature, all as raw bytes. `Drand.Scheme` owns the mapping from a drand
//! scheme to those parameters, so this crate holds no drand knowledge beyond
//! the curve.
//!
//! A pairing check costs around a millisecond, past the budget for a normal
//! scheduler, so the NIF runs on a dirty CPU scheduler.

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

#[rustler::nif(schedule = "DirtyCpu")]
fn verify(
    signature_group: Atom,
    dst: Binary,
    public_key: Binary,
    message: Binary,
    signature: Binary,
) -> NifResult<Atom> {
    let result = if signature_group == atoms::g1() {
        verify_g1(&dst, &public_key, &message, &signature)
    } else if signature_group == atoms::g2() {
        verify_g2(&dst, &public_key, &message, &signature)
    } else {
        Err(atoms::bad_group())
    };

    result
        .map(|()| atoms::ok())
        .map_err(|reason| Error::Term(Box::new(reason)))
}

// Signature on G1 (48 bytes compressed), public key on G2 (96 bytes).
fn verify_g1(dst: &[u8], public_key: &[u8], message: &[u8], signature: &[u8]) -> Result<(), Atom> {
    use blst::min_sig::{PublicKey, Signature};

    // key_validate decodes the key and checks it is in the group and not the
    // identity, so the verify call below can skip its own key check.
    let pk = PublicKey::key_validate(public_key).map_err(|_| atoms::bad_public_key())?;
    let sig = Signature::from_bytes(signature).map_err(|_| atoms::bad_signature())?;
    to_result(sig.verify(true, message, dst, &[], &pk, false))
}

// Signature on G2 (96 bytes compressed), public key on G1 (48 bytes).
fn verify_g2(dst: &[u8], public_key: &[u8], message: &[u8], signature: &[u8]) -> Result<(), Atom> {
    use blst::min_pk::{PublicKey, Signature};

    let pk = PublicKey::key_validate(public_key).map_err(|_| atoms::bad_public_key())?;
    let sig = Signature::from_bytes(signature).map_err(|_| atoms::bad_signature())?;
    to_result(sig.verify(true, message, dst, &[], &pk, false))
}

fn to_result(err: BLST_ERROR) -> Result<(), Atom> {
    match err {
        BLST_ERROR::BLST_SUCCESS => Ok(()),
        BLST_ERROR::BLST_BAD_ENCODING
        | BLST_ERROR::BLST_POINT_NOT_ON_CURVE
        | BLST_ERROR::BLST_POINT_NOT_IN_GROUP => Err(atoms::bad_signature()),
        _ => Err(atoms::verification_failed()),
    }
}

rustler::init!("Elixir.Drand.Native");
