defmodule Drand.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/truestamp/drand-ex"

  def project do
    [
      app: :drand,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      description: description(),
      package: package(),
      docs: docs(),
      name: "Drand",
      source_url: @source_url,
      test_coverage: [
        summary: [threshold: 100],
        # Drand.Native holds only the NIF stubs that the loaded library replaces.
        ignore_modules: [
          Drand.Native,
          Drand.Test.Vectors,
          Drand.Test.Fixtures,
          Drand.Test.HostileRelay,
          Drand.Test.Curve
        ]
      ],
      dialyzer: [
        plt_local_path: "priv/plts",
        plt_add_apps: [:ex_unit, :stream_data],
        flags: [:error_handling, :extra_return, :missing_return, :unmatched_returns]
      ]
    ]
  end

  def application do
    [extra_applications: [:crypto, :logger]]
  end

  def cli do
    [preferred_envs: [check: :test, "test.live": :test]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      # Builds native/drand_nif (BLS12-381 verification over blst). Needs a Rust
      # toolchain (1.85+) and a C compiler wherever this library is compiled.
      # The crate is rustler 0.37. The Hex package is only the Mix compiler and
      # loader, and both 0.37.x and 0.38.0 have been built and tested against
      # that crate (0.37.0 is retired, hence 0.37.1). The range stops before
      # 0.39 because rustler's Mix side has changed incompatibly between 0.x
      # minor versions, and a NIF library should not take an untested one.
      # Optional for dependents: with a Hex release's checksum file the NIF is
      # downloaded precompiled, and Rustler is needed only to build it.
      {:rustler, "~> 0.37.1 or ~> 0.38.0", optional: true, runtime: false},
      {:rustler_precompiled, "~> 0.10.1"},
      # Req 0.5 and 0.6.0 decompress response bodies by default (a
      # decompression bomb), and :request_timeout arrived in 0.7.0. Drand.HTTP
      # forces its own body handling, but 0.7 is the floor it is tested on.
      # Optional: verifying a round needs no HTTP, so an app that only calls
      # Drand.verify/2 need not pull it in. Drand.HTTP, the default transport,
      # exists only when Req is loaded.
      {:req, "~> 0.7", optional: true},
      {:plug, "~> 1.16", only: :test},
      {:stream_data, "~> 1.1", only: [:dev, :test]},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:benchee, "~> 1.3", only: :dev, runtime: false}
    ]
  end

  # `mix check` runs CI's Elixir gates in the test environment. CI also checks
  # the vector checksums, builds the docs and the Hex package, and runs the
  # Rust checks (see .github/workflows/ci.yml).
  defp require_checksum_file(_args) do
    if !File.exists?("checksum-Elixir.Drand.Native.exs") do
      Mix.raise(
        "checksum-Elixir.Drand.Native.exs is missing: download it from the " <>
          "GitHub release for v#{@version} first (see RELEASING.md)"
      )
    end
  end

  defp aliases do
    [
      check: [
        "format --check-formatted",
        "deps.unlock --check-unused",
        # Hex's tasks are not found after `compile --force` prunes code paths.
        "hex.audit",
        "compile --warnings-as-errors --force",
        "credo --strict",
        "deps.audit",
        "dialyzer",
        "test --cover --warnings-as-errors"
      ],
      # Opt-in tests against the public drand relays. Needs network access.
      "test.live": ["test --only live"],
      # Without the checksum file every user would build the NIF from source,
      # so publishing without it is refused (see RELEASING.md).
      "hex.publish": [&require_checksum_file/1, "hex.publish"]
    ]
  end

  defp description do
    "A drand client: fetch rounds from the League of Entropy relays over HTTP, " <>
      "verify their BLS signatures against a pinned chain, and watch for new rounds."
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{
        "GitHub" => @source_url,
        "drand" => "https://drand.love",
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      },
      # The crate sources are what a forced build needs: src/tests.rs is
      # cfg(test) and reads test/vectors, which is not shipped. List any new
      # source file here. The checksum file, which makes the package download
      # the precompiled NIF, exists only at release time (see RELEASING.md),
      # so it is added when present; hex.publish refuses to run without it.
      files:
        ~w(lib native/drand_nif/src/lib.rs native/drand_nif/Cargo.toml
           native/drand_nif/Cargo.lock native/drand_nif/.cargo/config.toml mix.exs
           README.md CHANGELOG.md LICENSE SECURITY.md .formatter.exs) ++
          Path.wildcard("checksum-*.exs")
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: ["README.md", "CHANGELOG.md", "SECURITY.md", "RELEASING.md"],
      groups_for_modules: [
        API: [Drand, Drand.Client, Drand.Watcher],
        Data: [Drand.Beacon, Drand.ChainInfo, Drand.Chains, Drand.Relay],
        Verification: [Drand.Verify, Drand.Scheme],
        Transport: [Drand.Transport, Drand.HTTP]
      ]
    ]
  end
end
