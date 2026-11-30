# Security policy

This library decides whether a randomness beacon round is genuine, so a bug
that makes it accept a round, a chain or a randomness value that is not the
real one is a security issue. So is any way for a relay or a crafted input
to crash the caller's node or use unbounded memory or time. The README's
"Security model" section describes what is trusted and what is checked.

## Reporting

Please report vulnerabilities privately, through GitHub's
[private vulnerability reporting](https://github.com/truestamp/drand-ex/security/advisories/new)
for this repository, rather than in a public issue. Include the version or
commit, what you sent or ran, and what happened.

You can expect an acknowledgement within a few days. Fixes are released as a
new version, with an advisory once users have had time to upgrade.

## Supported versions

Only the latest release receives security fixes.

## Precompiled NIFs

Hex releases download a precompiled NIF from this repository's GitHub
release for the same version, and check it against SHA-256 checksums that
ship inside the Hex package. A mismatch stops the build. To build from
source instead, set `DRAND_BUILD=1` (Rust 1.85+, a C compiler and Rustler
are then needed). See RELEASING.md for how the archives are built and
published.
