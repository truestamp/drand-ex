//! Tests for the decoding and verification logic, run with `cargo test`.
//!
//! They call `verify_signature` and friends directly, never the NIF, because
//! building an `Atom` outside a loaded NIF aborts. The known-answer vectors
//! are read from the repository's `test/vectors`, the same files the Elixir
//! conformance tests use.

use super::{Group, Reason, verify_g1, verify_g2, verify_signature};
use blst::BLST_ERROR;
use proptest::prelude::*;
use serde_json::Value;
use std::sync::OnceLock;

const G1_DST: &[u8] = b"BLS_SIG_BLS12381G1_XMD:SHA-256_SSWU_RO_NUL_";
const G2_DST: &[u8] = b"BLS_SIG_BLS12381G2_XMD:SHA-256_SSWU_RO_NUL_";

// The BLS12-381 base field modulus p, big-endian, 48 bytes.
const P: &str = "1a0111ea397fe69a4b1ba7b6434bacd764774b84f38512bf6730d2a0f6b0f6241eabfffeb153ffffb9feffffffffaaab";

// Mainnet quicknet round 1 signature plus the order-3 G1 point (0, 2). It
// verifies when the signature group check is skipped (see
// `torsion_vectors_verify_only_without_the_group_check`), so it guards that
// check. The Elixir tests use the same constant.
const G1_TORSION: &str = "acedaadb2e90078ab06cdef0e3f8baa9b4ad2a5dfa23f1cf3dc2102f8a33224e57ab9d158ab300a7601746263cf62e68";

// A G2 point on the curve but outside the subgroup, from the hardening audit.
const G2_TORSION: &str = "af6ca6b6db9d38532bde1912a1cf4e0d3317c763f45fd5bca7e1840e57f1a6edac79b5ac24a0680fbb00a1b0c90ec8f6179e7c120db21b0808c5c4d196c3f17026ef3c5f90e28e97c6e9fc8bd441e6a39af1a9524188a0ebe6326b3c3359ebbf";

/// One beacon to verify: everything `verify_signature` takes.
#[derive(Clone, Debug)]
struct Vector {
    name: String,
    group: Group,
    dst: &'static [u8],
    public_key: Vec<u8>,
    message: Vec<u8>,
    signature: Vec<u8>,
}

impl Vector {
    fn verify(&self) -> Result<(), Reason> {
        verify_signature(
            self.group,
            self.dst,
            &self.public_key,
            &self.message,
            &self.signature,
        )
    }

    fn with_signature(&self, signature: &[u8]) -> Result<(), Reason> {
        verify_signature(
            self.group,
            self.dst,
            &self.public_key,
            &self.message,
            signature,
        )
    }

    fn with_public_key(&self, public_key: &[u8]) -> Result<(), Reason> {
        verify_signature(
            self.group,
            self.dst,
            public_key,
            &self.message,
            &self.signature,
        )
    }
}

fn hex(s: &str) -> Vec<u8> {
    assert!(s.len() % 2 == 0, "odd-length hex: {s}");
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).expect("hex"))
        .collect()
}

fn sha256(data: &[u8]) -> Vec<u8> {
    let mut out = [0u8; 32];
    // SAFETY: blst_sha256 writes exactly 32 bytes to `out` and reads
    // `data.len()` bytes from `data`.
    unsafe { blst::blst_sha256(out.as_mut_ptr(), data.as_ptr(), data.len()) };
    out.to_vec()
}

/// The group, tag and chaining of a scheme ID, mirroring `Drand.Scheme`.
/// `None` for a scheme this library does not verify.
fn scheme(id: &str) -> Option<(Group, &'static [u8], bool)> {
    match id {
        "pedersen-bls-chained" => Some((Group::G2, G2_DST, true)),
        "pedersen-bls-unchained" => Some((Group::G2, G2_DST, false)),
        "bls-unchained-on-g1" => Some((Group::G1, G2_DST, false)),
        "bls-unchained-g1-rfc9380" => Some((Group::G1, G1_DST, false)),
        _ => None,
    }
}

fn vector(name: String, scheme_id: &str, public_key: &str, beacon: &Value) -> Option<Vector> {
    let (group, dst, chained) = scheme(scheme_id)?;
    let round = beacon["round"].as_u64().expect("round");
    let mut preimage = Vec::new();
    if chained {
        preimage.extend(hex(beacon["previous_signature"]
            .as_str()
            .expect("previous_signature")));
    }
    preimage.extend(round.to_be_bytes());
    Some(Vector {
        name: format!("{name} round {round}"),
        group,
        dst,
        public_key: hex(public_key),
        message: sha256(&preimage),
        signature: hex(beacon["signature"].as_str().expect("signature")),
    })
}

fn read_json(relative: &str) -> Value {
    let path = format!(
        "{}/../../test/vectors/{relative}",
        env!("CARGO_MANIFEST_DIR")
    );
    let text = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{path}: {e}"));
    serde_json::from_str(&text).unwrap_or_else(|e| panic!("{path}: {e}"))
}

/// Every valid beacon in test/vectors on a supported scheme, read once.
fn known_answers() -> &'static [Vector] {
    static VECTORS: OnceLock<Vec<Vector>> = OnceLock::new();
    VECTORS.get_or_init(read_known_answers)
}

fn read_known_answers() -> Vec<Vector> {
    let mut vectors = Vec::new();

    for name in [
        "mainnet-default",
        "mainnet-quicknet",
        "testnet-default",
        "testnet-quicknet-t",
    ] {
        let doc = read_json(&format!("live/{name}.json"));
        let info = &doc["info"];
        let scheme_id = info["scheme"].as_str().unwrap();
        let key = info["public_key"].as_str().unwrap();
        for beacon in doc["beacons"].as_array().unwrap() {
            vectors.extend(vector(name.to_string(), scheme_id, key, beacon));
        }
    }

    for v in read_json("upstream/drand-go-schemes.json")["vectors"]
        .as_array()
        .unwrap()
    {
        let scheme_id = v["scheme"].as_str().unwrap();
        let key = v["public_key"].as_str().unwrap();
        vectors.extend(vector(format!("go {scheme_id}"), scheme_id, key, v));
    }

    for c in read_json("upstream/drand-client-js.json")["cases"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|c| c["expect"] == "valid")
    {
        let (scheme_id, key) = match c.get("info_v1") {
            Some(info) => (&info["schemeID"], &info["public_key"]),
            None => (&c["scheme"], &c["public_key"]),
        };
        let scheme_id = scheme_id.as_str().unwrap();
        vectors.extend(vector(
            format!("js {scheme_id}"),
            scheme_id,
            key.as_str().unwrap(),
            &c["beacon"],
        ));
    }

    vectors
}

fn first(group: Group) -> Vector {
    known_answers()
        .iter()
        .find(|v| v.group == group && v.name.starts_with("mainnet"))
        .unwrap()
        .clone()
}

/// The quicknet round 1 vector (signature on G1).
fn g1() -> Vector {
    first(Group::G1)
}

/// The mainnet default round 1 vector (signature on G2).
fn g2() -> Vector {
    first(Group::G2)
}

fn other(group: Group) -> Group {
    match group {
        Group::G1 => Group::G2,
        Group::G2 => Group::G1,
    }
}

/// Compressed size of a signature in `group`, and of its public key.
fn sizes(group: Group) -> (usize, usize) {
    match group {
        Group::G1 => (48, 96),
        Group::G2 => (96, 48),
    }
}

fn infinity(len: usize) -> Vec<u8> {
    let mut bytes = vec![0u8; len];
    bytes[0] = 0xc0;
    bytes
}

/// A compressed point encoding whose x coordinate is `x` (big-endian, 48
/// bytes), padded with zero bytes to `len` (a G2 encoding carries x's
/// imaginary part first; the padding makes x = `x` + 0i).
fn compressed_x(x: &[u8], len: usize) -> Vec<u8> {
    let mut bytes = vec![0u8; len - x.len()];
    bytes.extend(x);
    bytes[0] |= 0x80;
    bytes
}

/// The uncompressed encodings of a vector's signature and key.
fn uncompressed(v: &Vector) -> (Vec<u8>, Vec<u8>) {
    match v.group {
        Group::G1 => {
            use blst::min_sig::{PublicKey, Signature};
            (
                Signature::uncompress(&v.signature)
                    .unwrap()
                    .serialize()
                    .to_vec(),
                PublicKey::uncompress(&v.public_key)
                    .unwrap()
                    .serialize()
                    .to_vec(),
            )
        }
        Group::G2 => {
            use blst::min_pk::{PublicKey, Signature};
            (
                Signature::uncompress(&v.signature)
                    .unwrap()
                    .serialize()
                    .to_vec(),
                PublicKey::uncompress(&v.public_key)
                    .unwrap()
                    .serialize()
                    .to_vec(),
            )
        }
    }
}

/// Adds two compressed G1 points; the second need not be in the subgroup.
fn add_g1(a: &[u8], b: &[u8]) -> Vec<u8> {
    use blst::*;
    let mut a_aff = blst_p1_affine::default();
    let mut b_aff = blst_p1_affine::default();
    let mut a_jac = blst_p1::default();
    let mut b_jac = blst_p1::default();
    let mut sum = blst_p1::default();
    let mut sum_aff = blst_p1_affine::default();
    let mut out = [0u8; 48];
    // SAFETY: each pointer is to a live, correctly sized value; the inputs
    // are 48-byte compressed encodings, checked by the length asserts.
    unsafe {
        assert_eq!((a.len(), b.len()), (48, 48));
        assert_eq!(
            blst_p1_uncompress(&mut a_aff, a.as_ptr()),
            BLST_ERROR::BLST_SUCCESS
        );
        // blst decodes (0, ±2) but reports it as outside the group.
        assert!(matches!(
            blst_p1_uncompress(&mut b_aff, b.as_ptr()),
            BLST_ERROR::BLST_SUCCESS | BLST_ERROR::BLST_POINT_NOT_IN_GROUP
        ));
        blst_p1_from_affine(&mut a_jac, &a_aff);
        blst_p1_from_affine(&mut b_jac, &b_aff);
        blst_p1_add_or_double(&mut sum, &a_jac, &b_jac);
        blst_p1_to_affine(&mut sum_aff, &sum);
        blst_p1_affine_compress(out.as_mut_ptr(), &sum_aff);
    }
    out.to_vec()
}

/// What blst's verify says when the signature group check is skipped, the
/// one gap the explicit `validate` in `verify_g1`/`verify_g2` closes.
fn verify_without_group_check(v: &Vector, signature: &[u8]) -> BLST_ERROR {
    match v.group {
        Group::G1 => {
            use blst::min_sig::{PublicKey, Signature};
            let pk = PublicKey::uncompress(&v.public_key).unwrap();
            let sig = Signature::uncompress(signature).unwrap();
            sig.verify(false, &v.message, v.dst, &[], &pk, false)
        }
        Group::G2 => {
            use blst::min_pk::{PublicKey, Signature};
            let pk = PublicKey::uncompress(&v.public_key).unwrap();
            let sig = Signature::uncompress(signature).unwrap();
            sig.verify(false, &v.message, v.dst, &[], &pk, false)
        }
    }
}

// ---------------------------------------------------------------------------
// Known answers

#[test]
fn every_known_answer_vector_verifies() {
    let vectors = known_answers();
    // 4 live files of 9 rounds each, plus the upstream vectors.
    assert!(vectors.len() >= 40, "only {} vectors", vectors.len());
    for group in [Group::G1, Group::G2] {
        assert!(vectors.iter().any(|v| v.group == group));
    }
    for (dst, group) in [
        (G1_DST, Group::G1),
        (G2_DST, Group::G1),
        (G2_DST, Group::G2),
    ] {
        assert!(
            vectors.iter().any(|v| v.dst == dst && v.group == group),
            "no {group:?} vector with that tag"
        );
    }
    for v in vectors {
        assert_eq!(v.verify(), Ok(()), "{}", v.name);
    }
}

#[test]
fn accepted_encodings_are_canonical() {
    // The only accepted encoding of a point is the one blst produces from it.
    for v in known_answers() {
        let (sig, pk) = match v.group {
            Group::G1 => {
                use blst::min_sig::{PublicKey, Signature};
                (
                    Signature::uncompress(&v.signature)
                        .unwrap()
                        .compress()
                        .to_vec(),
                    PublicKey::uncompress(&v.public_key)
                        .unwrap()
                        .compress()
                        .to_vec(),
                )
            }
            Group::G2 => {
                use blst::min_pk::{PublicKey, Signature};
                (
                    Signature::uncompress(&v.signature)
                        .unwrap()
                        .compress()
                        .to_vec(),
                    PublicKey::uncompress(&v.public_key)
                        .unwrap()
                        .compress()
                        .to_vec(),
                )
            }
        };
        assert_eq!(sig, v.signature, "{}", v.name);
        assert_eq!(pk, v.public_key, "{}", v.name);
    }
}

// ---------------------------------------------------------------------------
// Encodings that must be refused

#[test]
fn uncompressed_encodings_are_refused() {
    for v in [g1(), g2()] {
        let (sig, pk) = uncompressed(&v);
        let (sig_len, pk_len) = sizes(v.group);
        assert_eq!((sig.len(), pk.len()), (2 * sig_len, 2 * pk_len));

        assert_eq!(
            v.with_signature(&sig),
            Err(Reason::BadSignature),
            "{}",
            v.name
        );
        assert_eq!(
            v.with_public_key(&pk),
            Err(Reason::BadPublicKey),
            "{}",
            v.name
        );

        // The uncompressed form with the compression flag forced on is not a
        // valid encoding either.
        let mut flagged = sig.clone();
        flagged[0] |= 0x80;
        assert_eq!(v.with_signature(&flagged), Err(Reason::BadSignature));
    }
}

#[test]
fn a_cleared_compression_flag_is_refused() {
    for v in [g1(), g2()] {
        let mut sig = v.signature.clone();
        sig[0] &= 0x7f;
        assert_eq!(
            v.with_signature(&sig),
            Err(Reason::BadSignature),
            "{}",
            v.name
        );

        let mut pk = v.public_key.clone();
        pk[0] &= 0x7f;
        assert_eq!(
            v.with_public_key(&pk),
            Err(Reason::BadPublicKey),
            "{}",
            v.name
        );
    }
}

#[test]
fn every_wrong_length_is_refused() {
    for v in [g1(), g2()] {
        let (sig_len, pk_len) = sizes(v.group);
        for len in 0..=400 {
            // A prefix, or the real bytes padded with zeros.
            let mut sig = v.signature.clone();
            sig.resize(len, 0);
            let mut pk = v.public_key.clone();
            pk.resize(len, 0);
            if len != sig_len {
                assert_eq!(
                    v.with_signature(&sig),
                    Err(Reason::BadSignature),
                    "len {len}"
                );
            }
            if len != pk_len {
                assert_eq!(
                    v.with_public_key(&pk),
                    Err(Reason::BadPublicKey),
                    "len {len}"
                );
            }
        }
    }
}

#[test]
fn keys_and_signatures_from_the_other_group_are_refused() {
    let (a, b) = (g1(), g2());
    // A G2 key where a G1 key belongs, and the other way round.
    assert_eq!(a.with_public_key(&b.public_key), Err(Reason::BadPublicKey));
    assert_eq!(b.with_public_key(&a.public_key), Err(Reason::BadPublicKey));
    assert_eq!(a.with_signature(&b.signature), Err(Reason::BadSignature));
    assert_eq!(b.with_signature(&a.signature), Err(Reason::BadSignature));
    // A genuine vector checked as if its signature were on the other group.
    for v in [a, b] {
        let flipped = Vector {
            group: other(v.group),
            ..v.clone()
        };
        assert!(matches!(
            flipped.verify(),
            Err(Reason::BadPublicKey | Reason::BadSignature)
        ));
    }
}

#[test]
fn the_point_at_infinity_is_refused() {
    for v in [g1(), g2()] {
        let (sig_len, pk_len) = sizes(v.group);
        assert_eq!(
            v.with_signature(&infinity(sig_len)),
            Err(Reason::BadSignature)
        );
        assert_eq!(
            v.with_public_key(&infinity(pk_len)),
            Err(Reason::BadPublicKey)
        );

        // Non-canonical infinities: a set sign bit, or any non-zero payload.
        let mut signed = infinity(sig_len);
        signed[0] |= 0x20;
        assert_eq!(v.with_signature(&signed), Err(Reason::BadSignature));
        for i in 1..sig_len {
            let mut payload = infinity(sig_len);
            payload[i] = 1;
            assert_eq!(
                v.with_signature(&payload),
                Err(Reason::BadSignature),
                "byte {i}"
            );
        }
        let mut signed = infinity(pk_len);
        signed[0] |= 0x20;
        assert_eq!(v.with_public_key(&signed), Err(Reason::BadPublicKey));

        // The infinity flag on a genuine encoding.
        let mut flagged = v.signature.clone();
        flagged[0] |= 0x40;
        assert_eq!(v.with_signature(&flagged), Err(Reason::BadSignature));
    }
}

#[test]
fn x_coordinates_at_or_above_the_modulus_are_refused() {
    let p = hex(P);
    let mut p_plus_one = p.clone();
    *p_plus_one.last_mut().unwrap() += 1;
    let mut max = vec![0xffu8; 48];
    max[0] = 0x1f; // 2^381 - 1, the largest value that leaves the flags clear

    for v in [g1(), g2()] {
        let (sig_len, pk_len) = sizes(v.group);
        for x in [&p, &p_plus_one, &max] {
            let sig = compressed_x(x, sig_len);
            assert_eq!(
                v.with_signature(&sig),
                Err(Reason::BadSignature),
                "{}",
                v.name
            );
            let pk = compressed_x(x, pk_len);
            assert_eq!(
                v.with_public_key(&pk),
                Err(Reason::BadPublicKey),
                "{}",
                v.name
            );
        }
    }

    // x + p for the genuine G1 signature still fits in 381 bits when x is
    // small enough; it must not decode to the same point.
    let v = g1();
    let mut x = v.signature.clone();
    x[0] &= 0x1f;
    let mut carry = 0u16;
    let mut sum = vec![0u8; 48];
    for i in (0..48).rev() {
        let s = u16::from(x[i]) + u16::from(p[i]) + carry;
        sum[i] = s as u8;
        carry = s >> 8;
    }
    if carry == 0 && sum[0] < 0x20 {
        let mut sig = sum;
        sig[0] |= v.signature[0] & 0xe0;
        assert_eq!(v.with_signature(&sig), Err(Reason::BadSignature));
    }
}

#[test]
fn torsion_vectors_verify_only_without_the_group_check() {
    let v = g1();
    // Rebuild the G1 constant: the genuine signature plus (0, 2), whose
    // compressed form is the flag byte and a zero x (y = 2 is the smaller
    // root, so the sign bit is clear).
    assert_eq!(
        add_g1(&v.signature, &compressed_x(&[0], 48)),
        hex(G1_TORSION)
    );

    let forged = hex(G1_TORSION);
    assert_eq!(v.with_signature(&forged), Err(Reason::BadSignature));
    // The forgery is real: blst accepts it when its group check is off.
    assert_eq!(
        verify_without_group_check(&v, &forged),
        BLST_ERROR::BLST_SUCCESS
    );

    let v = g2();
    let point = hex(G2_TORSION);
    assert_eq!(v.with_signature(&point), Err(Reason::BadSignature));
    let sig = blst::min_pk::Signature::uncompress(&point).expect("on the curve");
    assert_eq!(
        sig.validate(false),
        Err(BLST_ERROR::BLST_POINT_NOT_IN_GROUP)
    );
}

// ---------------------------------------------------------------------------
// Well-formed inputs that must fail the pairing check

#[test]
fn a_flipped_sign_bit_fails_verification() {
    // Negating a point keeps it in the group, so this reaches the pairing.
    for v in [g1(), g2()] {
        let mut sig = v.signature.clone();
        sig[0] ^= 0x20;
        assert_eq!(v.with_signature(&sig), Err(Reason::VerificationFailed));
        let mut pk = v.public_key.clone();
        pk[0] ^= 0x20;
        assert_eq!(v.with_public_key(&pk), Err(Reason::VerificationFailed));
    }
}

#[test]
fn every_message_bit_flip_fails_verification() {
    for v in [g1(), g2()] {
        for bit in 0..v.message.len() * 8 {
            let mut message = v.message.clone();
            message[bit / 8] ^= 1 << (bit % 8);
            let tampered = Vector {
                message,
                ..v.clone()
            };
            assert_eq!(
                tampered.verify(),
                Err(Reason::VerificationFailed),
                "bit {bit}"
            );
        }
    }
}

#[test]
fn every_signature_and_key_bit_flip_is_refused() {
    for v in [g1(), g2()] {
        for bit in 0..v.signature.len() * 8 {
            let mut sig = v.signature.clone();
            sig[bit / 8] ^= 1 << (bit % 8);
            assert!(v.with_signature(&sig).is_err(), "{} sig bit {bit}", v.name);
        }
        for bit in 0..v.public_key.len() * 8 {
            let mut pk = v.public_key.clone();
            pk[bit / 8] ^= 1 << (bit % 8);
            assert!(v.with_public_key(&pk).is_err(), "{} key bit {bit}", v.name);
        }
    }
}

#[test]
fn the_wrong_tag_fails_verification() {
    let v = g1();
    assert_eq!(
        Vector {
            dst: G2_DST,
            ..v.clone()
        }
        .verify(),
        Err(Reason::VerificationFailed)
    );
    let v = g2();
    assert_eq!(
        Vector {
            dst: G1_DST,
            ..v.clone()
        }
        .verify(),
        Err(Reason::VerificationFailed)
    );
}

#[test]
fn odd_sized_tags_and_messages_fail_without_panicking() {
    let huge_tag = vec![0x41u8; 300];
    let huge_message = vec![7u8; 1 << 20];
    for v in [g1(), g2()] {
        for dst in [&b""[..], &huge_tag] {
            let f = |pk: &[u8], msg: &[u8], sig: &[u8]| match v.group {
                Group::G1 => verify_g1(dst, pk, msg, sig),
                Group::G2 => verify_g2(dst, pk, msg, sig),
            };
            assert_eq!(
                f(&v.public_key, &v.message, &v.signature),
                Err(Reason::VerificationFailed)
            );
        }
        let long = Vector {
            message: huge_message.clone(),
            ..v.clone()
        };
        assert_eq!(long.verify(), Err(Reason::VerificationFailed));
        let empty = Vector {
            message: Vec::new(),
            ..v.clone()
        };
        assert_eq!(empty.verify(), Err(Reason::VerificationFailed));
    }
}

#[test]
fn empty_input_is_a_bad_public_key() {
    for group in [Group::G1, Group::G2] {
        assert_eq!(
            verify_signature(group, b"", b"", b"", b""),
            Err(Reason::BadPublicKey)
        );
    }
}

// ---------------------------------------------------------------------------
// Properties

fn any_group() -> impl Strategy<Value = Group> {
    prop_oneof![Just(Group::G1), Just(Group::G2)]
}

/// Bytes of any length up to 300, or of exactly a compressed point size with
/// the compression flag set, so that some inputs get past the length check.
fn point_like() -> impl Strategy<Value = Vec<u8>> {
    prop_oneof![
        prop::collection::vec(any::<u8>(), 0..300),
        prop::collection::vec(any::<u8>(), 48).prop_map(|mut b| {
            b[0] |= 0x80;
            b
        }),
        prop::collection::vec(any::<u8>(), 96).prop_map(|mut b| {
            b[0] |= 0x80;
            b
        }),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 2000, ..ProptestConfig::default() })]

    #[test]
    fn random_bytes_never_verify(
        group in any_group(),
        dst in prop::collection::vec(any::<u8>(), 0..300),
        public_key in point_like(),
        message in prop::collection::vec(any::<u8>(), 0..300),
        signature in point_like(),
    ) {
        prop_assert!(verify_signature(group, &dst, &public_key, &message, &signature).is_err());
    }

    #[test]
    fn random_signatures_never_verify_under_a_genuine_key(
        g1_vector in any::<bool>(),
        signature in point_like(),
    ) {
        let v = if g1_vector { g1() } else { g2() };
        prop_assert!(v.with_signature(&signature).is_err());
    }

    #[test]
    fn mutated_genuine_signatures_never_verify(
        g1_vector in any::<bool>(),
        edits in prop::collection::vec((any::<prop::sample::Index>(), 1u8..=255), 1..8),
    ) {
        let v = if g1_vector { g1() } else { g2() };
        let mut sig = v.signature.clone();
        for (index, mask) in edits {
            let i = index.index(sig.len());
            sig[i] ^= mask;
        }
        // Edits can cancel out and restore the genuine bytes.
        prop_assume!(sig != v.signature);
        prop_assert!(v.with_signature(&sig).is_err());
    }

    #[test]
    fn mutated_genuine_keys_never_verify(
        g1_vector in any::<bool>(),
        edits in prop::collection::vec((any::<prop::sample::Index>(), 1u8..=255), 1..8),
    ) {
        let v = if g1_vector { g1() } else { g2() };
        let mut pk = v.public_key.clone();
        for (index, mask) in edits {
            let i = index.index(pk.len());
            pk[i] ^= mask;
        }
        prop_assume!(pk != v.public_key);
        prop_assert!(v.with_public_key(&pk).is_err());
    }

    #[test]
    fn genuine_signatures_never_verify_with_trailing_or_missing_bytes(
        g1_vector in any::<bool>(),
        extra in prop::collection::vec(any::<u8>(), 1..64),
        cut in 1usize..48,
    ) {
        let v = if g1_vector { g1() } else { g2() };
        let mut longer = v.signature.clone();
        longer.extend(&extra);
        prop_assert_eq!(v.with_signature(&longer), Err(Reason::BadSignature));
        let shorter = &v.signature[..v.signature.len() - cut];
        prop_assert_eq!(v.with_signature(shorter), Err(Reason::BadSignature));
    }
}

// blst's `portable` feature keeps the NIF from dying with SIGILL on x86_64
// CPUs without ADX, and `no-threads` keeps blst from starting threads inside
// the BEAM (see Cargo.toml). Neither shows up as a failure on CI's hardware,
// so this pins them.
#[test]
fn blst_is_built_portable_and_without_threads() {
    let manifest = include_str!("../Cargo.toml");
    let blst = manifest
        .lines()
        .find(|line| line.trim_start().starts_with("blst ="))
        .expect("Cargo.toml has a `blst = ...` dependency line");
    for feature in ["\"portable\"", "\"no-threads\""] {
        assert!(blst.contains(feature), "blst must enable {feature}: {blst}");
    }
}
