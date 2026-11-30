# Writes checksum-Elixir.Drand.Native.exs for the precompiled NIF archives in
# a directory, in the format `mix rustler_precompiled.download --all` writes,
# so a release can be checked before anything is published.
#
#     elixir scripts/checksum.exs <directory of *.tar.gz> [output file]
#
# The release workflow (.github/workflows/release.yml) runs it over the
# archives it built. See RELEASING.md.

{dir, out} =
  case System.argv() do
    [dir] -> {dir, "checksum-Elixir.Drand.Native.exs"}
    [dir, out] -> {dir, out}
    _ -> raise "usage: elixir scripts/checksum.exs <dir> [output]"
  end

archives = dir |> Path.join("**/*.tar.gz") |> Path.wildcard() |> Enum.sort_by(&Path.basename/1)
if archives == [], do: raise("no .tar.gz archives under #{dir}")

lines =
  for path <- archives do
    sha = :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)
    ~s(  "#{Path.basename(path)}" => "sha256:#{sha}",\n)
  end

File.write!(out, ["%{\n", lines, "}\n"])
IO.puts("wrote #{out} for #{length(archives)} archives")
