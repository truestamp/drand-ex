# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `Drand.Client`: a client for one chain, rooted in pinned chain info or a
  pinned chain hash, reading from relays in order with failover.
- `Drand.get/2`, `Drand.latest/2` (with an optional `:max_lag` freshness
  check), `Drand.info/1`, `Drand.verify/2`, `Drand.round_at/2` and
  `Drand.round_time/2`.
- `Drand.Watcher`: round-aligned watching, as messages or as a `Stream`.
- `Drand.Verify`: BLS verification of single rounds and of chained runs, for
  the `pedersen-bls-chained`, `pedersen-bls-unchained`, `bls-unchained-on-g1`
  and `bls-unchained-g1-rfc9380` schemes, through a Rust NIF over `blst`.
- `Drand.ChainInfo` and `Drand.Beacon`, parsing both v1 and v2 relay JSON and
  checking chain hashes and randomness.
- `Drand.Chains`: pinned mainnet and testnet chains and relays.
- `Drand.Transport` behaviour, with `Drand.HTTP` over `Req` as the default.
- Conformance tests against drand's Go and JavaScript test vectors and against
  live mainnet and testnet captures; property tests; opt-in live tests.

[Unreleased]: https://github.com/truestamp/drand-ex/commits/main
