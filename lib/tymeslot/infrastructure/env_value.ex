defmodule Tymeslot.Infrastructure.EnvValue do
  @moduledoc """
  Reads the raw value of an environment variable, with blank counting as unset.

  Docker Compose passes an empty `KEY=` line in `.env` through as an empty
  string, so a variable an operator left without a value arrives as `""`
  rather than `nil`.
  """

  @doc "The trimmed value, or `nil` when it is unset, empty or only whitespace."
  @spec blank_to_nil(String.t() | nil) :: String.t() | nil
  def blank_to_nil(nil), do: nil

  def blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  @doc """
  The trimmed entries of a comma-separated value, without the empty ones.

  `[]` when the value is unset or blank, or holds nothing but commas.
  """
  @spec list(String.t() | nil) :: [String.t()]
  def list(nil), do: []

  def list(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end
end
