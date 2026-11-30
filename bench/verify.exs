# What verification costs, per scheme, and what rejecting bad input costs.
#
#     mix run bench/verify.exs
#     mix run bench/verify.exs --time 10
#
# Uses the genuine rounds in test/vectors; no network. Compare runs on the
# same machine only.

Code.require_file("support/data.exs", __DIR__)

alias Drand.Bench.Data
alias Drand.{Native, Scheme, Verify}

{opts, _} = OptionParser.parse!(System.argv(), strict: [time: :integer])
time = Keyword.get(opts, :time, 3)
config = [time: time, warmup: 1, memory_time: 0.5, print: [fast_warning: false]]

by_scheme = Data.genuine_by_scheme()
IO.puts("schemes: #{by_scheme |> Map.keys() |> Enum.sort() |> Enum.join(", ")}\n")

# 1. One genuine round per scheme, through the public API. Drand.verify/2 is
#    what Drand.get/2 runs on every round it returns.
Benchee.run(
  Map.new(by_scheme, fn {scheme, {info, beacon}} ->
    {"verify #{scheme}", fn -> :ok = Drand.verify(info, beacon) end}
  end),
  [title: "Verify one genuine round"] ++ config
)

# 2. The NIF alone against the full Elixir path, on the two live schemes:
#    the difference is message building, length checks and the randomness
#    hash.
nif_jobs =
  for scheme <- ["bls-unchained-g1-rfc9380", "pedersen-bls-chained"], into: %{} do
    {info, beacon} = by_scheme[scheme]
    {:ok, s} = Scheme.fetch(scheme)
    {:ok, message} = Scheme.message(s, beacon.round, beacon.previous_signature)

    {"NIF only #{scheme}",
     fn ->
       :ok = Native.verify(s.signature_group, s.dst, info.public_key, message, beacon.signature)
     end}
  end

{qinfo, qbeacon} = by_scheme["bls-unchained-g1-rfc9380"]
{dinfo, dbeacon} = by_scheme["pedersen-bls-chained"]

Benchee.run(
  Map.merge(nif_jobs, %{
    "Drand.verify bls-unchained-g1-rfc9380" => fn -> :ok = Drand.verify(qinfo, qbeacon) end,
    "Drand.verify pedersen-bls-chained" => fn -> :ok = Drand.verify(dinfo, dbeacon) end
  }),
  [title: "NIF against the full verify path"] ++ config
)

# 3. Rejecting a bad round. A hostile relay can always make the client pay
#    for one pairing check (a well-formed signature over the wrong message);
#    every malformed input should be refused for far less.
wrong_round = %{qbeacon | round: qbeacon.round + 1}
short = %{qbeacon | signature: binary_part(qbeacon.signature, 0, 47)}
uncompressed = %{qbeacon | signature: Drand.Test.Vectors.hex(String.duplicate("00", 96))}
bad_randomness = %{qbeacon | randomness: <<0::256>>}

Benchee.run(
  %{
    "genuine (accepted)" => fn -> :ok = Verify.verify(qinfo, qbeacon) end,
    "wrong message (full pairing, rejected)" => fn ->
      {:error, :verification_failed} = Verify.verify(qinfo, wrong_round)
    end,
    "47-byte signature (length check)" => fn -> {:error, _} = Verify.verify(qinfo, short) end,
    "96-byte signature (length check)" => fn ->
      {:error, _} = Verify.verify(qinfo, uncompressed)
    end,
    "randomness mismatch (hash check)" => fn ->
      {:error, _} = Verify.verify(qinfo, bad_randomness)
    end,
    "round 2^64 (bounds check)" => fn ->
      {:error, _} = Verify.verify(qinfo, %{qbeacon | round: 18_446_744_073_709_551_616})
    end
  },
  [title: "Rejecting bad rounds (quicknet)"] ++ config
)

# 4. A chained run: verify_chain also checks each link.
{chain, beacons} =
  Enum.find(Data.sweep_rounds(), fn {chain, _} -> chain.scheme == "pedersen-bls-chained" end)

run =
  beacons
  |> Enum.sort_by(& &1.round)
  |> Enum.chunk_while(
    [],
    fn b, acc ->
      case acc do
        [prev | _] when b.round == prev.round + 1 -> {:cont, [b | acc]}
        _ -> {:cont, Enum.reverse(acc), [b]}
      end
    end,
    &{:cont, Enum.reverse(&1), []}
  )
  |> Enum.max_by(&length/1)

Benchee.run(
  %{
    "verify_chain #{length(run)} consecutive default rounds" => fn ->
      :ok = Verify.verify_chain(chain, run)
    end
  },
  [title: "Chained run"] ++ config
)
