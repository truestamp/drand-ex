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

## sweep/

Captured on 2026-11-29 by a sweep of every relay in `Drand.Chains`, each
over every API version it serves: `api`, `api2` and `api3.drand.sh` over v1
and v2, `drand.cloudflare.com` over v1, `pl-us` and `pl-eu.testnet.drand.sh`
over v1 and v2, and `testnet-api.drand.cloudflare.com` over v1. Bodies are
stored exactly as the relays served them.

One file per chain the relays serve:

| File | Chain hash | Rounds |
|---|---|---|
| `mainnet-quicknet.json` | `52db9ba7...c84e971` | 19 |
| `mainnet-default.json` | `8990e7a9...51b2ce` | 19 |
| `mainnet-evmnet.json` | `04f1e906...6ec8c3` | 1 |
| `testnet-quicknet-t.json` | `cc9c3984...41a9a5` | 19 |
| `testnet-default.json` | `84b2234f...ae4e02` | 19 |
| `testnet-evmnet-t.json` | `ddb36650...1a8da2` | 1 |

Each holds the chain info in both API versions' shapes (`info.v1`,
`info.v2`) and, for every round, its v1 and v2 bodies and `sources`: every
relay and API version that served that round, all byte-identical. The rounds
are 1, 2, 3, 1000 and 1,000,000, four historic rounds drawn at random (seed
`{2026, 11, 29}`), and a run of ten consecutive rounds from
`consecutive_run_start`. Every round was verified by this library when it
was captured. The `evmnet` chains use BN254, which this library does not
verify, so they carry only their info and round 1, for the unsupported-scheme
tests.

`edge-responses.json` holds the status, content type and body the relays
returned for requests outside the normal API: round 0, -1, `0001`, the round
after the latest, 1000 rounds ahead, 2^64-1 and 2^64, a nonexistent chain, a
malformed or 63-character chain hash, an upper-case chain hash, `/health`,
`/rounds/next` and the beacon-ID route. They come from `api.drand.sh` (v1
and v2) and `drand.cloudflare.com` (v1) for quicknet, plus the testnet's
`/rounds/next`.

`SHA256SUMS` covers every vector file; check it with
`cd test/vectors && shasum -a 256 -c SHA256SUMS`.
