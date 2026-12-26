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
    * moving bookings off the calendar that refused one, recorded in
      `writes_refused_calendar_id`, to another of its calendars
      (`ended_by_move?/3`), since the refusal may have been that calendar's
      alone. If it was not, the next booking flags it again;
    * taking the last meeting type that books into that calendar away from the
      integration, by moving, deleting or archiving it
      (`Tymeslot.Integrations.Calendar.WriteRefusalRelease`).

  A connection with no other problem stays in the scheduled sync and keeps its
  push channel (`CalendarIntegrationQueries.still_reading/1`), so the events it
  blocks time with stay current meanwhile.

  A calendar that signs in with a password reads and writes with the same
  login, so a completed sync does disprove a refused write there and nothing
  is recorded.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.WriteRefusalQueries
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Utils.UriUtils

  @typedoc """
  Where a booking write went: the integration, and the calendar it named
  there, nil for the integration's default booking calendar.
  """
  @type sent_to :: %{integration_id: pos_integer(), calendar_id: String.t() | nil}

  @message dgettext_noop(
             "integrations_calendar",
             "Your calendar connection does not allow Tymeslot to add bookings to it. Reconnect the integration and allow Tymeslot to create and edit events, or choose another calendar for bookings."
           )

  @doc """
  Flags `integration` for a booking its provider refused as unauthorised, and
  tells its owner when this is a `:new_flag` (`ReauthHandling.raise_flag/4`).
  The calendar recorded as refusing is the one its booking client writes to, so
  an `integration` that wrote to another than its default is passed as
  `BookingIntegrationResolver.booking_into/2` answers it.
  """
  @spec flag(CalendarIntegrationSchema.t()) ::
          {:ok, CalendarIntegrationSchema.t(), :new_flag | :already_flagged}
          | {:error, :not_found | :notification_failed}
  def flag(integration) do
    ReauthHandling.raise_flag(
      :calendar,
      %{integration | writes_refused_calendar_id: booking_calendar_id(integration)},
      @message,
      :write_unauthorized
    )
  end

  # The primary calendar by the id the integration lists it under, which is
  # the one the booking calendars are compared by; nil when it is not listed.
  defp booking_calendar_id(%{default_booking_calendar_id: id}) when is_binary(id) and id != "",
    do: id

  defp booking_calendar_id(integration) do
    case Defaults.booking_target(integration) do
      {_writable, %CalendarEntry{id: id}} -> id
      :none -> nil
    end
  end

  @doc """
  Whether moving bookings on `integration` from its calendar `from` to `to`
  ends its refused write: they leave the calendar that refused, or nothing
  books into that one any more. `booking_calendar_ids` are the calendars
  booked into before the move. A refusal recorded without its calendar ends
  with any move.
  """
  @spec ended_by_move?(
          CalendarIntegrationSchema.t(),
          {from :: String.t(), to :: String.t()},
          [String.t()]
        ) :: boolean()
  def ended_by_move?(%{writes_refused_at: nil}, _move, _booking_calendar_ids), do: false

  def ended_by_move?(%{writes_refused_calendar_id: refused}, {from, to}, booking_calendar_ids) do
    cond do
      same?(from, to) -> false
      is_nil(refused) -> true
      same?(to, refused) -> false
      same?(from, refused) -> true
      true -> not Enum.any?(booking_calendar_ids, &same?(&1, refused))
    end
  end

  defp same?(id, other_id), do: UriUtils.uri_safe_match?(id, other_id)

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
