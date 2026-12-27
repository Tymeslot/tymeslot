defmodule Tymeslot.Integrations.Calendar.Google.AnnouncedChanges do
  @moduledoc """
  Which of the changes in a Google delta a push channel is sure to have
  announced, for `Tymeslot.Integrations.Calendar.PushSilence` to judge the
  channel by.

  Google also changes events by itself and sends no notification of it. It
  does so mostly to meetings with a Meet link, about two weeks after they
  ended, and such a change looks like any other in the delta. Counting it
  would report a working channel as dead, so two kinds of event say nothing:

  - one that was already over when it changed, or whose end cannot be read;
  - an occurrence of a series, because a change Google makes to the series
    for a past occurrence can return the coming ones as changed too.

  A dead channel still shows at the next change to a single event that is not
  over.
  """

  @doc """
  The modification times (ISO 8601, as Google sent them) of the `events` whose
  change a working channel announces.
  """
  @spec modified_at([map()]) :: [String.t()]
  def modified_at(events) do
    for %{"updated" => updated, "end" => finish} = event <- events,
        not is_map_key(event, "recurringEventId"),
        changed_before_end?(updated, finish),
        do: updated
  end

  defp changed_before_end?(updated, finish) do
    with {:ok, changed} <- parse(updated),
         {:ok, ended} <- end_time(finish) do
      DateTime.before?(changed, ended)
    else
      _unreadable -> false
    end
  end

  defp end_time(%{"dateTime" => value}), do: parse(value)
  # The day after the last one, taken in UTC: hours do not matter here.
  defp end_time(%{"date" => value}) when is_binary(value), do: parse(value <> "T00:00:00Z")
  defp end_time(_missing), do: :error

  defp parse(value) when is_binary(value) do
    with {:ok, datetime, _offset} <- DateTime.from_iso8601(value), do: {:ok, datetime}
  end

  defp parse(_missing), do: :error
end
