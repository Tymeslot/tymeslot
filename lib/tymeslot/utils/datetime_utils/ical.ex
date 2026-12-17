defmodule Tymeslot.Utils.DateTimeUtils.ICal do
  @moduledoc "iCal/CalDAV datetime formatting and parsing."

  @doc """
  Parses an iCal datetime string (various formats supported).

  Formats:
  - UTC time: 20240726T163000Z
  - Local time: 20240726T163000
  - Date only: 20240726
  """
  @spec parse_ical_datetime(String.t()) :: {:ok, NaiveDateTime.t() | Date.t()} | {:error, term()}
  def parse_ical_datetime(datetime_str) when is_binary(datetime_str) do
    cond do
      # UTC time: 20240726T163000Z
      String.ends_with?(datetime_str, "Z") ->
        datetime_str
        |> String.trim_trailing("Z")
        |> parse_basic_datetime()

      # Local time: 20240726T163000
      String.contains?(datetime_str, "T") ->
        parse_basic_datetime(datetime_str)

      # Date only: 20240726
      String.match?(datetime_str, ~r/^\d{8}$/) ->
        case Regex.run(~r/(\d{4})(\d{2})(\d{2})/, datetime_str) do
          [_match, year, month, day] ->
            Date.new(
              String.to_integer(year),
              String.to_integer(month),
              String.to_integer(day)
            )

          nil ->
            {:error, "Invalid date format"}
        end

      true ->
        {:error, "Unrecognized datetime format"}
    end
  end

  defp parse_basic_datetime(datetime_str) do
    case Regex.run(~r/(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})/, datetime_str) do
      [_match, year, month, day, hour, minute, second] ->
        NaiveDateTime.new(
          String.to_integer(year),
          String.to_integer(month),
          String.to_integer(day),
          String.to_integer(hour),
          String.to_integer(minute),
          String.to_integer(second)
        )

      nil ->
        {:error, "Invalid datetime format"}
    end
  end
end
