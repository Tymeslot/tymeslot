defmodule Tymeslot.Security.RateLimiter.Limits.Area do
  @moduledoc """
  One area's share of the rate-limit table. `Tymeslot.Security.RateLimiter.Limits`
  reads only the areas it lists, so an area missing from that list has every
  one of its limits missing from the table.
  """

  @doc """
  The area's entries, by name, in the shape `Tymeslot.Security.RateLimiter.Limits`
  describes.
  """
  @callback limits() :: %{atom() => keyword()}

  @doc """
  The tables merged into one. Raises on a name in more than one, rather than
  let one entry silently replace the other.
  """
  @spec merge_disjoint([%{atom() => keyword()}]) :: %{atom() => keyword()}
  def merge_disjoint(tables) do
    Enum.reduce(tables, %{}, fn table, merged ->
      case merged |> Map.take(Map.keys(table)) |> Map.keys() do
        [] -> Map.merge(merged, table)
        names -> raise ArgumentError, "rate limits defined twice: #{inspect(Enum.sort(names))}"
      end
    end)
  end
end
