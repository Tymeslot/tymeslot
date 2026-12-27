defmodule Tymeslot.Meetings.AttendeeNotifications.Membership do
  @moduledoc """
  The notices for a change of who attends an event: an invitation (method
  `:request`) to each guest added and a cancellation to each guest removed,
  always from the organiser the caller names.

  `Tymeslot.Meetings.AttendeeNotifications` is the entry point and documents
  the behaviour; its `attendees_added/3`, `attendees_removed/3` and
  `membership_changed/4` delegate here.

  `attendees_added/3` and `attendees_removed/3` send at once for an edit the
  caller already knows. `membership_changed/4` works the change out from the
  event before and after a write, and holds the emails back
  (`Dispatcher.schedule_membership/4`) while the write waits to be replayed
  to the calendar. A change accepted at once while emails held for the event
  still wait for their job, which only checks for the replay now and then,
  sends them along with its own, so that nobody hears of a change twice. A move
  to another calendar or an edit of a whole series, which leaves the job nothing
  to read, sends them first (`send_all_held/3`).

  A guest removed by a write to a whole series, or to one occurrence and every
  following one, is off every date it reached, so their cancellation takes every
  entry they hold for those (`SeriesIdentity.written_entries/1`).
  """

  alias Tymeslot.Integrations.Calendar.Attendee
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.ProviderCalendarSeriesQueries
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.AttendeeNotifications.Dispatcher
  alias Tymeslot.Meetings.AttendeeNotifications.ExchangeNotes
  alias Tymeslot.Meetings.AttendeeNotifications.IcalMethod
  alias Tymeslot.Meetings.AttendeeNotifications.Recipients
  alias Tymeslot.Meetings.AttendeeNotifications.ReplayWait
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity
  alias Tymeslot.Repo

  @type result :: {:ok, :sent | :noop | :not_organiser} | {:error, term}

  @typep event :: AttendeeNotifications.event()
  @typep attendee :: AttendeeNotifications.attendee()

  @doc false
  @spec attendees_added(event, [attendee], pos_integer()) :: result
  def attendees_added(_event, [], _owner_user_id), do: {:ok, :noop}

  def attendees_added(event, new_attendees, owner_user_id) when is_list(new_attendees),
    do: notify(event, new_attendees, owner_user_id, :attendees_added, :charge)

  @doc false
  @spec attendees_removed(event, [attendee], pos_integer()) :: result
  def attendees_removed(_event, [], _owner_user_id), do: {:ok, :noop}

  def attendees_removed(event, removed_attendees, owner_user_id)
      when is_list(removed_attendees),
      do: notify(event, removed_attendees, owner_user_id, :attendees_removed, :charge)

  @doc false
  @spec membership_changed(event, event, pos_integer(), keyword()) :: %{
          added: result | {:ok, :after_sync},
          removed: result | {:ok, :after_sync}
        }
  def membership_changed(original_event, updated_event, owner_user_id, opts \\ []) do
    charge = if Keyword.get(opts, :sent_later, false), do: :charged_only, else: :charge
    before = attendee_list(original_event)
    now = attendee_list(updated_event)
    added = missing_from(now, before)
    removed = before |> missing_from(now) |> reject_never_invited(updated_event)

    cond do
      added == [] and removed == [] ->
        %{added: {:ok, :noop}, removed: {:ok, :noop}}

      ReplayWait.awaiting_replay?(updated_event) ->
        after_replay(before, updated_event, owner_user_id, added, removed)

      charge == :charged_only ->
        notify_both(updated_event, added, removed, owner_user_id, :charged_only)

      true ->
        with_held(updated_event, added, removed, owner_user_id)
    end
  end

  # The invitation held for them went with the change that removed them.
  defp reject_never_invited(removed, updated_event) do
    never_invited = Map.get(updated_event, :never_invited, [])
    Enum.reject(removed, &(Recipients.email(&1) in never_invited))
  end

  # The row the emails are written from need not be the one that was edited, so
  # the edit is applied to it. Whoever the edit itself added or removed is left
  # to `membership_changed/4`, which its caller goes on to call with the answer
  # on the event: what was held is no longer there to tell it whom to leave out.
  @doc false
  @spec send_all_held(event, pos_integer(), map()) :: {:ok, [String.t()]} | {:error, term}
  def send_all_held(event, owner_user_id, changes \\ %{}) do
    %{calendar_integration_id: integration_id, uid: uid} = event
    before = attendee_list(event)
    now = event |> Map.merge(changes) |> attendee_list()
    removed = missing_from(before, now)

    with {:ok, row} <- held_event(integration_id, SeriesIdentity.series_uid(event) || uid),
         row = SeriesIdentity.edited(row, event, changes),
         {:ok, {_added, to_cancel}} <-
           send_held(row, missing_from(now, before), removed, owner_user_id) do
      {:ok, removed |> missing_from(to_cancel) |> Enum.map(&Recipients.email/1)}
    else
      {:error, :not_found} -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The cached event emails are held for under `uid`. A sync replaces the row of a
  new series with one per occurrence, and the first of those then stands for the
  series, under its uid, which the guests are charged under.
  """
  @spec held_event(pos_integer(), String.t()) ::
          {:ok, ProviderCalendarEventSchema.t()} | {:error, :not_found}
  def held_event(integration_id, uid) do
    with {:error, :not_found} <- ProviderCalendarEventQueries.get_by_uid(integration_id, uid),
         {:ok, first} <- ProviderCalendarSeriesQueries.get_first_occurrence(integration_id, uid),
         do: {:ok, %{first | uid: uid}}
  end

  # Tells the guests this change added or removed, after those of the changes
  # held for `event`, which has been replayed by now. When those cannot be
  # scheduled they stay held, and this change's with them: the job compares
  # with who attended before any of it.
  defp with_held(event, added, removed, owner_user_id) do
    case send_held(event, added, removed, owner_user_id) do
      {:ok, {added, removed}} -> notify_both(event, added, removed, owner_user_id, :charge)
      {:error, _reason} = error -> %{added: error, removed: error}
    end
  end

  # Answers whom of `added` and `removed` there is still to tell: a guest a held
  # change added and this one removed was never invited, and is not cancelled.
  defp send_held(event, added, removed, owner_user_id) do
    Repo.transaction(fn ->
      case Dispatcher.take_membership(event) do
        nil ->
          {added, removed}

        before_held ->
          now = attendee_list(event)
          before_held = attendee_list(before_held)
          {added, held_added} = own_and_held(missing_from(now, before_held), added)
          {removed, held_removed} = own_and_held(missing_from(before_held, now), removed)

          with {:ok, _told} <-
                 notify(event, held_added, owner_user_id, :attendees_added, :charged_only),
               {:ok, _told} <-
                 notify(event, held_removed, owner_user_id, :attendees_removed, :charged_only) do
            {added, removed}
          else
            {:error, reason} -> Repo.rollback(reason)
          end
      end
    end)
  end

  # The guests `owed` a notice, those this change is about first.
  defp own_and_held(owed, own) do
    own = MapSet.new(own, &Recipients.email/1)
    Enum.split_with(owed, &(Recipients.email(&1) in own))
  end

  defp notify_both(event, added, removed, owner_user_id, charge) do
    %{
      added: notify(event, added, owner_user_id, :attendees_added, charge),
      removed: notify(event, removed, owner_user_id, :attendees_removed, charge)
    }
  end

  # A guest may change their own copy of someone else's event, but inviting or
  # cancelling for its attendees is the organiser's to do, as on delete.
  defp notify(_event, [], _owner_user_id, _change, _charge), do: {:ok, :noop}

  defp notify(event, attendees, owner_user_id, change, charge) do
    if Recipients.organised_by?(event, owner_user_id) do
      attendees
      |> Recipients.reject_excluded(event, owner_user_id)
      |> send_notice(event, owner_user_id, change, charge)
    else
      {:ok, :not_organiser}
    end
  end

  defp send_notice([], _event, _owner_user_id, _change, _charge), do: {:ok, :noop}

  # Sent above every revision a guest was sent for the entry
  # (`AttendeeNotifications.sent_sequence/2`), so that a guest removed and
  # invited again, or the other way round, ends on the later email.
  defp send_notice(recipients, event, owner_user_id, change, charge) do
    {method, sequence} =
      IcalMethod.for(change,
        current_sequence:
          AttendeeNotifications.sent_sequence(event, SeriesIdentity.entry_uid(event))
      )

    extra = %{
      user_id: owner_user_id,
      removed: change == :attendees_removed,
      other_entries: series_entries(event, change, sequence),
      event_notes: if(change == :attendees_added, do: ExchangeNotes.source(event)),
      event_recurrence_rule: new_series_rule(event, change, charge)
    }

    case AttendeeNotifications.send_immediate(
           event,
           recipients,
           method,
           sequence,
           extra,
           charge
         ) do
      :ok -> {:ok, :sent}
      {:error, reason} -> {:error, reason}
    end
  end

  # An invitation brings the event's own entry alone.
  defp series_entries(event, :attendees_removed, sequence),
    do:
      event
      |> SeriesIdentity.written_entries()
      |> IcalMethod.sequenced(:attendees_removed, sequence)

  defp series_entries(_event, _change, _sequence), do: []

  # A change to a series is never saved to sync later, so guests told of one
  # that was are being invited to a series just created, as a whole.
  defp new_series_rule(event, :attendees_added, :charged_only),
    do: Map.get(event, :recurrence_rule)

  defp new_series_rule(_event, _change, _charge), do: nil

  # Held back until the change saved to sync later reaches the calendar. Only
  # the organiser's guests are owed anything, so nothing is held for anyone
  # else's event.
  defp after_replay(before, event, owner_user_id, added, removed) do
    result =
      if Recipients.organised_by?(event, owner_user_id),
        do: hold(before, event, owner_user_id),
        else: {:ok, :not_organiser}

    %{added: unless_none(added, result), removed: unless_none(removed, result)}
  end

  defp hold(before, event, owner_user_id) do
    case Dispatcher.schedule_membership(
           event.calendar_integration_id,
           event.uid,
           before,
           owner_user_id
         ) do
      {:ok, :scheduled} -> {:ok, :after_sync}
      {:error, reason} -> {:error, reason}
    end
  end

  defp unless_none([], _result), do: {:ok, :noop}
  defp unless_none(_attendees, result), do: result

  defp attendee_list(%{} = event), do: attendee_list(Map.get(event, :attendees) || [])
  defp attendee_list(attendees), do: Enum.map(attendees, &Attendee.normalise/1)

  # The attendees of `list` whose address `other` does not carry, once each.
  defp missing_from(list, other) do
    present = MapSet.new(other, &Recipients.email/1)

    list
    |> Enum.reject(fn attendee ->
      email = Recipients.email(attendee)
      is_nil(email) or MapSet.member?(present, email)
    end)
    |> Enum.uniq_by(&Recipients.email/1)
  end
end
