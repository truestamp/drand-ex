defmodule Drand.Codec do
  @moduledoc false
  # Shared decoding of the hex and integer fields in drand's JSON, and the
  # integer ranges drand's wire formats can carry.

  # drand rounds are uint64 on the wire and in the signed message, so a larger
  # integer would be hashed modulo 2^64 and alias a genuine round.
  @max_round 0xFFFF_FFFF_FFFF_FFFF

  @doc "True for an integer drand can carry as a round: 1..2^64-1."
  defguard is_round(value) when is_integer(value) and value >= 1 and value <= @max_round

  # The chain hash commits to period as uint32 and genesis_time as int64.
  @max_period 0xFFFF_FFFF
  @min_int64 -0x8000_0000_0000_0000
  @max_int64 0x7FFF_FFFF_FFFF_FFFF

  @doc "True for a chain period the chain hash can carry: 1..2^32-1 seconds."
  defguard is_period(value) when is_integer(value) and value >= 1 and value <= @max_period

  @doc "True for a genesis time the chain hash can carry: a signed 64-bit integer."
  defguard is_genesis_time(value)
           when is_integer(value) and value >= @min_int64 and value <= @max_int64

  @spec hex(term(), atom()) :: {:ok, binary()} | {:error, {:invalid_field, atom()}}
  def hex(value, field) when is_binary(value) do
    case Base.decode16(value, case: :mixed) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, {:invalid_field, field}}
    end
  end

  def hex(_value, field), do: {:error, {:invalid_field, field}}

  @spec round(term(), atom()) :: {:ok, pos_integer()} | {:error, {:invalid_field, atom()}}
  def round(value, _field) when is_round(value), do: {:ok, value}
  def round(_value, field), do: {:error, {:invalid_field, field}}

  @spec pos_integer(term(), atom()) :: {:ok, pos_integer()} | {:error, {:invalid_field, atom()}}
  def pos_integer(value, _field) when is_integer(value) and value > 0, do: {:ok, value}
  def pos_integer(_value, field), do: {:error, {:invalid_field, field}}

  @spec integer(term(), atom()) :: {:ok, integer()} | {:error, {:invalid_field, atom()}}
  def integer(value, _field) when is_integer(value), do: {:ok, value}
  def integer(_value, field), do: {:error, {:invalid_field, field}}

  @spec string(term(), atom()) :: {:ok, String.t()} | {:error, {:invalid_field, atom()}}
  def string(value, _field) when is_binary(value) and value != "", do: {:ok, value}
  def string(_value, field), do: {:error, {:invalid_field, field}}

  @spec encode(binary()) :: String.t()
  def encode(bytes), do: Base.encode16(bytes, case: :lower)
end
