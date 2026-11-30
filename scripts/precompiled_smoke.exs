# Run inside a fresh app that depends on drand and was compiled without Rust,
# from precompiled NIF archives (see .github/workflows/release.yml): checks
# that the precompiled NIF loaded, and that it verifies a genuine round of
# every live scheme and rejects a tampered one.
#
#     mix run path/to/precompiled_smoke.exs path/to/drand/test/vectors/live

[vectors] = System.argv()

for name <- ["mainnet-quicknet", "mainnet-default"] do
  doc = vectors |> Path.join("#{name}.json") |> File.read!() |> JSON.decode!()
  {:ok, info} = Drand.ChainInfo.from_map(doc["info"])
  {:ok, beacon} = doc["beacons"] |> hd() |> Drand.Beacon.from_map()

  :ok = Drand.verify(info, beacon)
  {:error, _} = Drand.verify(info, %{beacon | round: beacon.round + 1})
  IO.puts("#{name}: round #{beacon.round} verified, tampered round rejected")
end

# The NIF came from an archive: Rustler is not even a dependency here.
false = Code.ensure_loaded?(Rustler)
IO.puts("precompiled NIF OK on #{:erlang.system_info(:system_architecture)}")
