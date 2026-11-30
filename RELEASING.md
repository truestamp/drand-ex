# Releasing

A release is a git tag, a GitHub release carrying the precompiled NIFs, and a
Hex package whose checksum file pins those NIFs. Downloads come from the
GitHub release, so the repository must be public before the first Hex
release.

## 1. Prepare

- `@version` in `mix.exs` is the new version. The precompiled NIF file names
  and the release URL in `lib/drand/native.ex` both come from it.
- `CHANGELOG.md` has a section for the version, dated, with the
  "Unreleased" entries moved under it.
- `main` is green in CI. Run the precompiled build by hand first
  (Actions, "Precompiled NIFs", "Run workflow"): it builds all ten targets
  and installs each native one into a fresh app without Rust. It also runs
  on any push to `main` that touches the NIF.

## 2. Tag

```sh
jj bookmark set main -r <commit>   # if needed
jj git push --bookmark main
git tag -a v0.1.0 -m "v0.1.0" <commit>
git push origin v0.1.0
```

The "Precompiled NIFs" workflow then builds every target, runs the install
checks, checks the tag matches `@version`, and creates a **draft** GitHub
release holding the ten `.tar.gz` archives and
`checksum-Elixir.Drand.Native.exs`. Once the repository is public, each
archive also gets a build provenance attestation
(`gh attestation verify <file> --repo truestamp/drand-ex`).

## 3. Publish the GitHub release

Read the draft and publish it. The archives must be downloadable before the
Hex package exists, because installing the package downloads them.

## 4. Get the checksum file

Download `checksum-Elixir.Drand.Native.exs` from the release into the
repository root. It is not tracked in git (`.gitignore`). Then check it
against what is actually published:

```sh
mix rustler_precompiled.download Drand.Native --all --print
```

This downloads every archive from the release and rewrites the checksum file
from them. `git diff --no-index` against the downloaded copy should show no
change.

## 5. Publish to Hex

```sh
rm -rf native/drand_nif/target
mix hex.build --unpack            # check: checksum file present, no target/
mix hex.publish
```

`mix hex.build` must list `checksum-Elixir.Drand.Native.exs`. Without it,
every user builds from source.

## 6. Check

In a scratch app with no Rust on the PATH, add `{:drand, "~> <version>"}`,
run `mix deps.get && mix compile`, and verify a round. Then delete the local
checksum file.

## If a precompiled NIF is wrong

Hex versions are immutable after an hour, and the archives are pinned by the
package's checksums. Retire the Hex version (`mix hex.retire drand <version>
security|invalid --message "..."`) and release a new version. Do not replace
archives on an existing GitHub release: the checksums would no longer match
and installs would fail.
