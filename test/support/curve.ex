defmodule Drand.Test.Curve do
  @moduledoc false
  # BLS12-381 point encodings in plain Elixir, for tests: decodes a
  # compressed G1 (48-byte) or G2 (96-byte) point to affine coordinates,
  # checks it is on the curve, re-encodes it, and builds the other byte
  # strings a lax decoder would read as the same point. It is independent of
  # blst, and does no pairing or subgroup check.
  #
  # The encoding is the one drand and blst use (the ZCash format): the top
  # three bits of the first byte are the compression flag, the infinity flag
  # and the sign of y, and a G2 coordinate c0 + c1*u is written c1 then c0.

  import Bitwise

  @p 0x1A0111EA397FE69A4B1BA7B6434BACD764774B84F38512BF6730D2A0F6B0F6241EABFFFEB153FFFFB9FEFFFFFFFFAAAB
  @half div(@p - 1, 2)
  @fp_bytes 48
  @flag_bits 3
  @x_bits @fp_bytes * 8 - @flag_bits

  def modulus, do: @p

  @doc "Decodes a canonical compressed point: `{:ok, {group, x, y}}` or `:error`."
  def decode(<<1::1, 0::1, sign::1, x::size(@x_bits)>>) when x < @p do
    with {:ok, y} <- fp_sqrt(fp_add(fp_pow(x, 3), 4)) do
      {:ok, {:g1, x, pick(y, sign, &fp_large?/1, &fp_neg/1)}}
    end
  end

  def decode(<<1::1, 0::1, sign::1, x1::size(@x_bits), x0::size(@fp_bytes * 8)>>)
      when x1 < @p and x0 < @p do
    x = {x0, x1}

    with {:ok, y} <- fp2_sqrt(fp2_add(fp2_mul(fp2_mul(x, x), x), {4, 4})) do
      {:ok, {:g2, x, pick(y, sign, &fp2_large?/1, &fp2_neg/1)}}
    end
  end

  def decode(_bytes), do: :error

  @doc "The canonical compressed encoding of a decoded point."
  def compress({:g1, x, y}), do: <<1::1, 0::1, bit(fp_large?(y))::1, x::size(@x_bits)>>

  def compress({:g2, {x0, x1}, y}),
    do: <<1::1, 0::1, bit(fp2_large?(y))::1, x1::size(@x_bits), x0::size(@fp_bytes * 8)>>

  @doc "The uncompressed encoding: x then y, all three flags clear."
  def uncompress({:g1, x, y}), do: <<x::size(@fp_bytes * 8), y::size(@fp_bytes * 8)>>

  def uncompress({:g2, {x0, x1}, {y0, y1}}),
    do:
      <<x1::size(@fp_bytes * 8), x0::size(@fp_bytes * 8), y1::size(@fp_bytes * 8),
        y0::size(@fp_bytes * 8)>>

  @doc "True when a decoded point satisfies its curve equation."
  def on_curve?({:g1, x, y}), do: fp_mul(y, y) == fp_add(fp_pow(x, 3), 4)
  def on_curve?({:g2, x, y}), do: fp2_mul(y, y) == fp2_add(fp2_mul(fp2_mul(x, x), x), {4, 4})

  @doc """
  Other byte strings for the point that `bytes` encodes: the uncompressed
  form, the uncompressed form with the compression flag set, and the
  compressed form with a coordinate of x replaced by itself plus p where that
  still fits in 381 bits. A strict decoder rejects them all.
  """
  def non_canonical(bytes) do
    {:ok, point} = decode(bytes)
    uncompressed = uncompress(point)
    <<first, rest::binary>> = uncompressed

    [uncompressed: uncompressed, uncompressed_flagged: <<first ||| 0x80, rest::binary>>] ++
      x_plus_p(point)
  end

  defp x_plus_p({:g1, x, y}) do
    if x + @p < 1 <<< @x_bits,
      do: [x_plus_p: <<1::1, 0::1, bit(fp_large?(y))::1, x + @p::size(@x_bits)>>],
      else: []
  end

  defp x_plus_p({:g2, {x0, x1}, y}) do
    sign = bit(fp2_large?(y))

    Enum.concat([
      if(x1 + @p < 1 <<< @x_bits,
        do: [x1_plus_p: <<1::1, 0::1, sign::1, x1 + @p::size(@x_bits), x0::size(@fp_bytes * 8)>>],
        else: []
      ),
      if(x0 + @p < 1 <<< (@fp_bytes * 8),
        do: [x0_plus_p: <<1::1, 0::1, sign::1, x1::size(@x_bits), x0 + @p::size(@fp_bytes * 8)>>],
        else: []
      )
    ])
  end

  defp bit(true), do: 1
  defp bit(false), do: 0

  defp pick(y, sign, large?, neg), do: if(bit(large?.(y)) == sign, do: y, else: neg.(y))

  ## Fp

  defp fp_add(a, b), do: rem(a + b, @p)
  defp fp_sub(a, b), do: rem(a - b + @p, @p)
  defp fp_mul(a, b), do: rem(a * b, @p)
  defp fp_neg(0), do: 0
  defp fp_neg(a), do: @p - a
  defp fp_pow(a, e), do: :crypto.mod_pow(a, e, @p) |> :binary.decode_unsigned()
  defp fp_large?(y), do: y > @half

  # p = 3 mod 4, so a square root of a is a^((p+1)/4) when one exists.
  defp fp_sqrt(a) do
    root = fp_pow(a, div(@p + 1, 4))
    if fp_mul(root, root) == rem(a, @p), do: {:ok, root}, else: :error
  end

  ## Fp2 = Fp[u] / (u^2 + 1), as {c0, c1}

  defp fp2_add({a0, a1}, {b0, b1}), do: {fp_add(a0, b0), fp_add(a1, b1)}

  defp fp2_mul({a0, a1}, {b0, b1}),
    do: {fp_sub(fp_mul(a0, b0), fp_mul(a1, b1)), fp_add(fp_mul(a0, b1), fp_mul(a1, b0))}

  defp fp2_neg({a0, a1}), do: {fp_neg(a0), fp_neg(a1)}

  # Lexicographic order as blst and drand define it: c1 decides, unless it is 0.
  defp fp2_large?({c0, 0}), do: fp_large?(c0)
  defp fp2_large?({_c0, c1}), do: fp_large?(c1)

  defp fp2_pow(a, e), do: fp2_pow(a, e, {1, 0})
  defp fp2_pow(_a, 0, acc), do: acc

  defp fp2_pow(a, e, acc) do
    acc = if (e &&& 1) == 1, do: fp2_mul(acc, a), else: acc
    fp2_pow(fp2_mul(a, a), e >>> 1, acc)
  end

  # Algorithm 9 of Adj and Rodriguez-Henriquez, "Square root computation over
  # even extension fields" (p = 3 mod 4).
  defp fp2_sqrt(a) do
    a1 = fp2_pow(a, div(@p - 3, 4))
    alpha = fp2_mul(fp2_mul(a1, a1), a)
    x0 = fp2_mul(a1, a)
    minus_one = {@p - 1, 0}

    root =
      if alpha == minus_one do
        fp2_mul({0, 1}, x0)
      else
        fp2_mul(fp2_pow(fp2_add({1, 0}, alpha), div(@p - 1, 2)), x0)
      end

    if fp2_mul(root, root) == a, do: {:ok, root}, else: :error
  end
end
