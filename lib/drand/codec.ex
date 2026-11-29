defmodule Drand.Codec do
  @moduledoc false
  # Shared decoding of the hex and integer fields in drand's JSON.

  @spec hex(term(), atom()) :: {:ok, binary()} | {:error, {:invalid_field, atom()}}
  def hex(value, field) when is_binary(value) do
    case Base.decode16(value, case: :mixed) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, {:invalid_field, field}}
    end
  end

  def hex(_value, field), do: {:error, {:invalid_field, field}}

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
