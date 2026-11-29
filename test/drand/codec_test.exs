defmodule Drand.CodecTest do
  use ExUnit.Case, async: true

  # The guards are macros, so these expand them at run time, outside a guard,
  # as well as checking each range's bounds.
  defp expand(guard, value) do
    quoted =
      quote do
        require Drand.Codec
        Drand.Codec.unquote(guard)(unquote(Macro.escape(value)))
      end

    {result, _binding} = Code.eval_quoted(quoted)
    result
  end

  test "is_round/1 is 1..2^64-1" do
    for value <- [1, 2 ** 64 - 1], do: assert(expand(:is_round, value))
    for value <- [0, -1, 2 ** 64, 1.0, "1", nil], do: refute(expand(:is_round, value))
  end

  test "is_period/1 is 1..2^32-1" do
    for value <- [1, 2 ** 32 - 1], do: assert(expand(:is_period, value))
    for value <- [0, 2 ** 32, 3.0], do: refute(expand(:is_period, value))
  end

  test "is_genesis_time/1 is a signed 64-bit integer" do
    for value <- [-(2 ** 63), 0, 2 ** 63 - 1], do: assert(expand(:is_genesis_time, value))
    for value <- [-(2 ** 63) - 1, 2 ** 63, 1.0], do: refute(expand(:is_genesis_time, value))
  end
end
