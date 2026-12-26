defmodule Tymeslot.Integrations.Calendar.SyncNotice do
  @moduledoc """
  What a calendar connection that otherwise works has to tell its owner about its
  syncs, whichever provider it is with.
  """

  alias Tymeslot.Integrations.Calendar.CalDAV.Errors, as: CalDAVErrors
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.DelegatedMailboxes
  alias Tymeslot.Integrations.Calendar.Exchange.SyncErrors, as: ExchangeSyncErrors
  alias Tymeslot.Integrations.Calendar.Outlook.UncachedCalendars
  alias Tymeslot.Integrations.Calendar.UnreadEvents

  @doc """
  Whether `sync_error`, as stored on an integration, is the notice of a sync that
  completed rather than the reason of one that failed: another person's mailbox
  that could not be read (`DelegatedMailboxes.mailbox_notice?/1`), a CalDAV
  calendar the server refuses (`CalDAV.Errors.refused_calendar_notice?/1`), days
  Exchange will not list in full (`Exchange.SyncErrors.items_unlisted_notice?/1`),
  or events that could not be read (`UnreadEvents.notice?/1`).
  """
  @spec completed_sync?(String.t() | nil) :: boolean()
  def completed_sync?(sync_error) do
    DelegatedMailboxes.mailbox_notice?(sync_error) or
      CalDAVErrors.refused_calendar_notice?(sync_error) or
      ExchangeSyncErrors.items_unlisted_notice?(sync_error) or
      UnreadEvents.notice?(sync_error)
  end

  @doc """
  The calendars of `integration` that cannot be read, which the booking page and
  the published feed go without (`Outlook.UncachedCalendars.left_out/1`).
  """
  @spec left_out_calendars(map()) :: [CalendarEntry.t()]
  defdelegate left_out_calendars(integration), to: UncachedCalendars, as: :left_out
end
