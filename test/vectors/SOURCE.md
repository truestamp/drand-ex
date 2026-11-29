# Test vectors

## upstream/

Known-answer tests copied from drand's own test suites, extracted verbatim
(round, public key, signatures, scheme and expected outcome) into JSON.

| File | Source | Commit |
|---|---|---|
| `drand-go-schemes.json` | [drand/drand `crypto/schemes_test.go`](https://github.com/drand/drand/blob/8e5f218eb1c331616e78f48f3fd13ceda61f0a53/crypto/schemes_test.go), `TestVerifyBeacon` | `8e5f218eb1c331616e78f48f3fd13ceda61f0a53` |
| `drand-client-js.json` | [drand/drand-client `test/beacon-verification.test.ts`](https://github.com/drand/drand-client/blob/0370e7dd5c0f09685ffea290a81af2451e97700e/test/beacon-verification.test.ts), `verifyBeacon` | `0370e7dd5c0f09685ffea290a81af2451e97700e` |

Together they cover all five scheme IDs: `pedersen-bls-chained`,
`pedersen-bls-unchained`, `bls-unchained-on-g1`, `bls-unchained-g1-rfc9380`
and `bls-bn254-unchained-on-g1` (which this library reports as unsupported).
The upstream tests that build chain info from a bare public key use a
placeholder chain hash, so those cases are checked against bare chain info;
cases with full chain info have their real chain hash checked too.

## live/

Rounds captured from the public relays on 2026-11-29: chain info from both API
versions, and rounds 1, 2, 3, 1000, 1001, 1002 and the three latest rounds of
each chain, with each round's v1 and v2 responses checked to agree before
saving.

| File | Chain hash | Relay |
|---|---|---|
| `mainnet-default.json` | `8990e7a9...51b2ce` | https://api.drand.sh |
| `mainnet-quicknet.json` | `52db9ba7...c84e971` | https://api.drand.sh |
| `testnet-default.json` | `84b2234f...ae4e02` | https://pl-us.testnet.drand.sh |
| `testnet-quicknet-t.json` | `cc9c3984...41a9a5` | https://pl-us.testnet.drand.sh |

`SHA256SUMS` covers every vector file; check it with
`cd test/vectors && shasum -a 256 -c SHA256SUMS`.
