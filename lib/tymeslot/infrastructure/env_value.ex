defmodule Tymeslot.Infrastructure.EnvValue do
  @moduledoc """
  Reads the raw value of an environment variable, with blank counting as unset.

  Docker Compose passes an empty `KEY=` line in `.env` through as an empty
  string, so a variable an operator left without a value arrives as `""`
  rather than `nil`.
  """

  alias Tymeslot.Timezones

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

  @doc """
  The boolean in the environment variable `name`'s `value`, or `default` when
  it is unset or blank. Accepts `true`, `1`, `yes`, `false`, `0` and `no` in any
  case, and raises `ArgumentError`, naming the variable, for anything else.

  For a switch where a misspelt value must not silently leave the default in
  force.
  """
  @spec boolean!(String.t(), String.t() | nil, boolean()) :: boolean()
  def boolean!(name, value, default) when is_boolean(default) do
    case blank_to_nil(value) do
      nil -> default
      trimmed -> parse_boolean!(name, String.downcase(trimmed))
    end
  end

  defp parse_boolean!(_name, value) when value in ~w[true 1 yes], do: true
  defp parse_boolean!(_name, value) when value in ~w[false 0 no], do: false

  defp parse_boolean!(name, value),
    do: raise(ArgumentError, "#{name} must be true or false, got #{inspect(value)}")

  @doc """
  The IANA timezone in the environment variable `name`'s `value`, renamed zones
  normalised, or `nil` when it is unset or blank. Raises `ArgumentError`,
  naming the variable, for a zone the timezone database does not know.
  """
  @spec timezone!(String.t(), String.t() | nil) :: String.t() | nil
  def timezone!(name, value) do
    with trimmed when is_binary(trimmed) <- blank_to_nil(value) do
      timezone = Timezones.normalize(trimmed)

      if Timezones.valid?(timezone),
        do: timezone,
        else:
          raise(
            ArgumentError,
            "#{name} must be an IANA timezone such as Europe/Berlin, got #{inspect(value)}"
          )
    end
  end

  @doc """
  The port number in the environment variable `name`'s `value`, or `nil` when
  it is unset or blank. Raises `ArgumentError`, naming the variable, for
  anything but a whole number from 1 to 65535.
  """
  @spec port!(String.t(), String.t() | nil) :: 1..65_535 | nil
  def port!(name, value) do
    with trimmed when is_binary(trimmed) <- blank_to_nil(value) do
      case Integer.parse(trimmed) do
        {port, ""} when port in 1..65_535 ->
          port

        _invalid ->
          raise ArgumentError,
                "#{name} must be a port number from 1 to 65535, got #{inspect(value)}"
      end
    end
  end
end
