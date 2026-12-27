defmodule Tymeslot.Integrations.Calendar.Exchange.RequestWindows do
  @moduledoc """
  Slices a range into consecutive windows no longer than an EWS operation
  accepts in one request.

  The windows are half-open: each ends where the next begins, so they tile the
  range exactly and no stretch of it is asked for twice.
  """

  @type window :: {DateTime.t(), DateTime.t()}

  @doc """
  The windows of at most `max_days` days that tile `from` to `to`, in order.

  A range that is empty or inverted is handed on as one window rather than
  none: no request at all would read as a success that found nothing, so the
  server is left to say what it makes of it.
  """
  @spec tile(DateTime.t(), DateTime.t(), pos_integer()) :: [window(), ...]
  def tile(from, to, max_days) do
    if DateTime.compare(from, to) == :lt do
      from
      |> Stream.iterate(&DateTime.add(&1, max_days, :day))
      |> Stream.take_while(&(DateTime.compare(&1, to) == :lt))
      |> Enum.map(&{&1, Enum.min([DateTime.add(&1, max_days, :day), to], DateTime)})
    else
      [{from, to}]
    end
  end

  @doc """
  The two halves of `window`, or `:error` for one of `min_days` days or less,
  which is not to be sliced further.
  """
  @spec halve(window(), pos_integer()) :: {:ok, {window(), window()}} | :error
  def halve({from, to}, min_days) do
    seconds = DateTime.diff(to, from, :second)

    if seconds > min_days * 86_400 do
      middle = DateTime.add(from, div(seconds, 2), :second)
      {:ok, {{from, middle}, {middle, to}}}
    else
      :error
    end
  end
end
