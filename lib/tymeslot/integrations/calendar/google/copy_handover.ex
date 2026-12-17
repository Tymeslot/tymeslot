defmodule Tymeslot.Integrations.Calendar.Google.CopyHandover do
  @moduledoc """
  Hands on the cached rows of a Google calendar that stops being used, or
  stops blocking, outside a sync.

  A meeting several calendars hold is cached as one row, filed under one of
  them (`Google.CalendarCopies`). Once that calendar is no longer used, the
  row is no longer read, although the booking calendar may hold the meeting
  too, and its delta says nothing of an event that has not changed. So a sync
  is requested: a requested one lists the booking calendar in full
  (`Tymeslot.Workers.SyncGoogleCalendarWorker.enqueue/1`), as every sync does
  the other selected calendars, and the row passes to the one that holds it.

  A sync that finds a calendar gone hands its rows on by itself
  (`Google.SyncCycle`).
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Google.CalendarCopies
  alias Tymeslot.Integrations.Calendar.ProviderCalendarLabelQueries
  alias Tymeslot.Integrations.Calendar.SyncSchedule

  @doc """
  Whether any of the calendars `calendar_ids` of `integration` has cached
  rows another calendar may have to take. Always false for a provider other
  than Google.
  """
  @spec needed?(CalendarIntegrationSchema.t(), [String.t()]) :: boolean()
  def needed?(%{provider: "google"} = integration, [_first | _rest] = calendar_ids) do
    labels = Enum.flat_map(calendar_ids, &CalendarCopies.labels(integration, &1))
    ProviderCalendarLabelQueries.any_filed_under?(integration.id, labels)
  end

  def needed?(_integration, _calendar_ids), do: false

  @doc """
  Requests the sync that hands on the rows of `calendar_ids`, calendars of
  `integration` just de-selected, when `needed?/2`. They are de-selected
  either way, so a request that cannot be queued is logged.
  """
  @spec request(CalendarIntegrationSchema.t(), [String.t()]) :: :ok
  def request(integration, calendar_ids) do
    with true <- needed?(integration, calendar_ids),
         {:error, reason} <- SyncSchedule.request_sync(integration) do
      Logger.warning("Could not request a sync to hand on a Google calendar's events",
        calendar_integration_id: integration.id,
        error: LogFormat.reason(reason)
      )
    end

    :ok
  end
end
