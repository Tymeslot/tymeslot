defmodule Tymeslot.CalendarGrid.GuestUpdate do
  @moduledoc """
  Tells an event's guests about the changes made to it since a starting
  point, in one update: the calendar surface's "Tell guests".

  Only the organiser of an event on a calendar they can write may send it
  (`EditGuard.guest_update/3`); anything else is refused before anything is
  enqueued, whatever the client sent.

  An edit of one event is sent through the debounced pipeline
  (`AttendeeNotifications.event_updated_confirm/3`). An edit of this and
  every following occurrence of a series, or of all of them, drops the
  series' cached rows, which that pipeline would read, so it is sent at once
  from both versions (`AttendeeNotifications.series_updated_confirm/4`).

  The debounced update is held for a while before it goes out, so later
  edits join it: `held_until/1` says until when one is still held, and
  `cancel/3` drops it, so the guests are told nothing after all.
  `send_held/1` and `send_held_in_series/1` send it early, for a write about
  to delete the cached rows it would be written from, and
  `send_held_membership/3` does the same for the emails to the guests a change
  added or removed.
  """

  alias Tymeslot.AccountLimits.SendingBudget
  alias Tymeslot.CalendarGrid.EditGuard
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.Attendee
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.ProviderCalendarSeriesQueries
  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.AttendeeNotifications.Charges

  require Logger

  @type refusal :: :booking | :unauthorized | :read_only | :not_organiser

  @doc """
  Tells `event`'s guests what changed since `opened_with`, the event as it
  was. `scope` is the series scope the changes were written with (`nil`,
  `:this_only`, `:following` or `:all`).

  `{:ok, :sent}` once the update is on its way, `{:ok, :noop}` when there
  is nothing guests would see or nobody to tell, `{:error, refusal}` when
  the user may not send it, `{:error, :sending_limit, message}` when the
  guests the user never invited through Tymeslot do not fit their sending
  budget (`AttendeeNotifications.Charges.charge/3`), and
  `{:error, reason}` when it could not be enqueued.
  """
  @spec tell(pos_integer(), [map()], map(), map(), atom() | nil) ::
          {:ok, :sent | :noop}
          | {:error, refusal() | term()}
          | SendingBudget.refusal()
  def tell(user_id, integrations, opened_with, event, scope) do
    with :ok <- EditGuard.guest_update(user_id, integrations, event),
         :ok <- Charges.charge(event, guests(event), user_id),
         do: send_update(user_id, opened_with, event, scope)
  end

  defp send_update(user_id, opened_with, event, scope) when scope in [:following, :all],
    do: AttendeeNotifications.series_updated_confirm(opened_with, event, user_id, scope)

  defp send_update(_user_id, opened_with, event, _scope) do
    guests = guests(event)

    case AttendeeNotifications.event_updated(opened_with, event, guests) do
      {:needs_confirmation, summary} ->
        AttendeeNotifications.event_updated_confirm(event, summary, guests)

      {:ok, :no_changes} ->
        {:ok, :noop}
    end
  end

  defp guests(event),
    do: event |> Map.get(:attendees) |> List.wrap() |> Enum.map(&Attendee.normalise/1)

  @doc """
  Whether `event` has guests and differs, in anything they would see, from
  `opened_with`, the event as it was. After a write to its series, the guests
  of the other dates it changed count too (`t:SeriesEntries.guest_entry/0`).
  Guests added or removed since were told once their write was accepted, so the
  guest lists are left out of the comparison.
  """
  @spec untold?(map() | nil, map() | nil) :: boolean()
  def untold?(%{} = opened_with, %{} = event) do
    case guests(event) ++ other_guests(event) do
      [] ->
        false

      guests ->
        match?(
          {:needs_confirmation, _summary},
          AttendeeNotifications.event_updated(opened_with, event, guests)
        )
    end
  end

  def untold?(_opened_with, _event), do: false

  defp other_guests(%{guest_entry: %{other_guests: addresses}}),
    do: Enum.map(addresses, &%{email: &1})

  defp other_guests(_event), do: []

  @doc """
  When the update held for `event`'s guests goes out, or nil when none is
  held. Only a cached calendar event has one; anything else has none.
  """
  @spec held_until(map()) :: DateTime.t() | nil
  def held_until(%ProviderCalendarEventSchema{} = event),
    do: AttendeeNotifications.pending_due_at(event)

  def held_until(_event), do: nil

  @doc """
  Drops the update held for `event`'s guests, the hold the caller knew was
  due at `held_until` (`held_until/1`), so they are told nothing:
  `{:ok, :cancelled}`; when none was held any more, `{:ok, :already_sent}`
  when that hold has gone out, or `{:ok, :not_held}` when it went some other
  way (cancelled from another tab), even if an earlier update went out
  before it. Refused, like `tell/5`, unless the user organises the event on
  a calendar they can write.
  """
  @spec cancel(pos_integer(), [map()], map(), DateTime.t()) ::
          {:ok, :cancelled | :already_sent | :not_held} | {:error, refusal()}
  def cancel(user_id, integrations, event, %DateTime{} = held_until) do
    with :ok <- EditGuard.guest_update(user_id, integrations, event) do
      case cancel_held(event, held_until) do
        {:ok, :cancelled} -> {:ok, :cancelled}
        {:ok, :sent} -> {:ok, :already_sent}
        {:ok, :none} -> {:ok, :not_held}
      end
    end
  end

  @doc """
  Sends the update held for `event`'s guests at once, if one is held. A move
  to another calendar calls it before it deletes the event's cached row: the
  email is written from that row, so it changes the entry the guests hold.
  The event on the other calendar has a uid of its own, which would give
  them a second one.

  Never fails the write it is part of, which has reached the calendar by
  then: a failure is logged.
  """
  @spec send_held(map()) :: :ok
  def send_held(%{calendar_integration_id: integration_id, uid: uid}) do
    send_rows(integration_id, fn ->
      with {:ok, row} <- ProviderCalendarEventQueries.get_by_uid(integration_id, uid),
           do: {:ok, [row]}
    end)
  end

  @doc """
  Sends at once the invitations and cancellations held for `event`, or for the
  series it belongs to, until a change saved to sync later reached the calendar.
  A move to another calendar and a write to the whole series call it before they
  delete the cached rows, without which nobody would be told. An edit of every
  occurrence passes its `changes`, so that an invitation states the series as the
  calendar now holds it. It never fails either: a failure is logged.

  Answers the addresses of the guests `changes` removed before they were ever
  invited, for the edited event to carry as `:never_invited`.
  """
  @spec send_held_membership(map(), pos_integer(), map()) :: [String.t()]
  def send_held_membership(event, user_id, changes \\ %{}) do
    case AttendeeNotifications.send_held_membership(event, user_id, changes) do
      {:ok, never_invited} -> never_invited
      {:error, reason} -> held_not_sent(event, LogFormat.reason(reason))
    end
  rescue
    error -> held_not_sent(event, inspect(error.__struct__))
  end

  defp held_not_sent(event, reason) do
    log_not_sent(event.calendar_integration_id, reason)
    []
  end

  @doc """
  `send_held/1` for every occurrence of the series `stored` belongs to,
  before a write to the whole series deletes its cached rows.

  `stored` is the row the write was made from, as it was before it. The row
  itself may hold that edit by now, which the guests are told of only if the
  organiser asks. A change still waiting to reach the calendar is left out:
  the write took the series as the calendar holds it, without that change.
  """
  @spec send_held_in_series(map()) :: :ok
  def send_held_in_series(%{calendar_integration_id: integration_id} = stored) do
    send_rows(integration_id, fn ->
      with {:ok, address} <- Occurrence.series_address(stored) do
        {:ok,
         integration_id
         |> ProviderCalendarSeriesQueries.list_rows(address)
         |> Enum.map(&if(&1.id == stored.id, do: stored, else: &1))
         |> Enum.filter(&(&1.sync_state == "synced"))}
      end
    end)
  end

  # Rows that cannot be found are gone already, and hold nothing.
  defp send_rows(integration_id, find_rows) do
    with {:ok, rows} <- find_rows.(),
         {:error, reason} <- AttendeeNotifications.send_pending(rows) do
      log_not_sent(integration_id, LogFormat.reason(reason))
    end

    :ok
  rescue
    error -> log_not_sent(integration_id, inspect(error.__struct__))
  end

  defp log_not_sent(integration_id, reason) do
    Logger.error("Could not send a guest update held for a calendar event about to be replaced",
      calendar_integration_id: integration_id,
      reason: reason
    )
  end

  defp cancel_held(%ProviderCalendarEventSchema{} = event, held_until),
    do: AttendeeNotifications.cancel_pending(event, held_until)

  defp cancel_held(_not_cached, _held_until), do: {:ok, :none}
end
