defmodule Tymeslot.Infrastructure.Logging.LogLevel do
  @moduledoc """
  The level of a recurring job's completion line.

  A sync or sweep that runs every few minutes finds nothing on most runs, and
  a line saying so each time buries the runs that did something. Such a line
  is `:debug` when every count in it is zero and `:info` otherwise.
  """

  @doc "The level for a completion line reporting `counts` (one count, or a list)."
  @spec for_counts(non_neg_integer() | [non_neg_integer()]) :: :debug | :info
  def for_counts(counts) do
    if counts |> List.wrap() |> Enum.any?(&(&1 > 0)), do: :info, else: :debug
  end
end
