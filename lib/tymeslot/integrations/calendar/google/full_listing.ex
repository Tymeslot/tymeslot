defmodule Tymeslot.Integrations.Calendar.Google.FullListing do
  @moduledoc """
  When the booking calendar of a Google integration is next to be read in full.

  A sync-token delta reports what changed. An occurrence of a series nobody
  edits changes nothing by coming within the sync window
  (`Tymeslot.Integrations.Calendar.Sync.window/0`), and Google documents no
  report of it, so the calendar is listed in full once a week, which keeps the
  cache well ahead of every view of it. The last such listing is recorded in
  `last_full_sync_at`: a bootstrap, or a listing of the whole window that Google
  answered.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema

  @every_days 7

  @doc """
  Whether the booking calendar of `integration` is to be listed in full at
  `now`: a week after its last full listing. One with none recorded is due on
  one day of the week, by its id, so that all of a deployment's calendars are
  not listed at once.
  """
  @spec due?(CalendarIntegrationSchema.t(), DateTime.t()) :: boolean()
  def due?(%CalendarIntegrationSchema{last_full_sync_at: nil, id: id}, now),
    do:
      now |> DateTime.to_date() |> Date.to_gregorian_days() |> rem(@every_days) ==
        rem(id, @every_days)

  def due?(%CalendarIntegrationSchema{last_full_sync_at: listed_at}, now),
    do: DateTime.diff(now, listed_at, :day) >= @every_days

  @doc """
  Records that Google listed the booking calendar of `integration` in full, in
  the run that began at `started_at`.
  """
  @spec record(CalendarIntegrationSchema.t(), DateTime.t()) :: :ok
  def record(%CalendarIntegrationSchema{} = integration, started_at) do
    attrs = %{last_full_sync_at: DateTime.truncate(started_at, :second)}

    case CalendarIntegrationQueries.update_sync_state(integration, attrs) do
      {:ok, _updated} ->
        :ok

      {:error, changeset} ->
        Logger.warning("Failed to record a full listing of a Google calendar",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(changeset)
        )
    end
  end
end
