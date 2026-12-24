defmodule Tymeslot.Integrations.Calendar.WriteRefusal do
  @moduledoc """
  A Google or Outlook connection that reads but may not write: the provider
  refused a booking as unauthorised while its syncs go on completing.

  It is flagged `needs_reauth` for `:write_unauthorized`, which keeps
  bookings away from it. A completed sync clears the flag for any other cause
  (`Tymeslot.Workers.SyncHealth`), but proves nothing about writing, so the
  refusal is also recorded in `writes_refused_at`, which outlives a later
  diagnosis replacing the cause. While it stands, a completed sync leaves the
  integration flagged for the refused write (`uphold/1`).

  No successful write can end it, as a flagged integration is sent none. It
  ends when the owner acts:

    * reconnecting, which replaces the grant
      (`CalendarIntegrationQueries.update_credentials/2`);
    * choosing another of its calendars for bookings, the default one or a
      meeting type's (`Calendar.Blocking`), since the refusal may have been
      that calendar's alone. If it was not, the next booking flags it again.

  A connection with no other problem stays in the scheduled sync
  (`CalendarIntegrationQueries.list_active_page/2`), so the events it blocks
  time with stay current meanwhile.

  A calendar that signs in with a password reads and writes with the same
  login, so a completed sync does disprove a refused write there and nothing
  is recorded.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.WriteRefusalQueries
  alias Tymeslot.Integrations.Shared.ReauthHandling

  @message dgettext_noop(
             "integrations_calendar",
             "Your calendar connection does not allow Tymeslot to add bookings to it. Reconnect the integration and allow Tymeslot to create and edit events, or choose another calendar for bookings."
           )

  @doc """
  Flags `integration` for a booking its provider refused as unauthorised, and
  tells its owner (`ReauthHandling.flag_and_notify/4`).
  """
  @spec flag(CalendarIntegrationSchema.t()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, :not_found | :notification_failed}
  def flag(integration),
    do: ReauthHandling.flag_and_notify(:calendar, integration, @message, :write_unauthorized)

  @doc """
  Keeps `integration` flagged for a refused write that still stands, after a
  completed sync: `:upheld`, or `:none` when no refusal stands and the sync
  may clear the flag. The stored row decides, so a refusal its owner ended
  while the sync ran is not brought back.
  """
  @spec uphold(CalendarIntegrationSchema.t()) :: :upheld | :none
  def uphold(%CalendarIntegrationSchema{needs_reauth: false, writes_refused_at: nil}), do: :none
  def uphold(integration), do: WriteRefusalQueries.uphold(integration, @message)

  @doc """
  Whether a refused write is all that keeps `integration` flagged: it reads,
  and would take bookings again if its owner gave them another calendar.
  """
  @spec only_problem?(CalendarIntegrationSchema.t()) :: boolean()
  def only_problem?(%{writes_refused_at: %DateTime{}, reauth_cause: cause}),
    do: cause == :write_unauthorized

  def only_problem?(_integration), do: false
end
