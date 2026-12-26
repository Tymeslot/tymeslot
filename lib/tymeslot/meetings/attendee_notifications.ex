defmodule Tymeslot.Meetings.AttendeeNotifications do
  @moduledoc """
  Single public entry point for every calendar-event attendee message.

  All call sites — dashboard create/edit flows, inline edits, booking
  cancellations, ad-hoc meetings — go through this module. It is the boundary
  between the rest of the codebase and the notification subsystem
  (`ChangeDetector`, `ChangeSummary`, `IcalMethod`, `Dispatcher`, `Worker`).

  ## Semantics

    * `event_created/2` — sends invitations immediately, one per attendee,
      less the organiser's own addresses. Used for newly-created events that
      already have attendees attached.
    * `event_updated/3` — pure diff. Returns `{:ok, :no_changes}` when nothing
      notifiable has changed or the event has no attendees; otherwise returns
      `{:needs_confirmation, ChangeSummary.t}` so the caller can show a
      confirmation modal.
    * `event_updated_confirm/3` — called after the user confirms; delegates
      to the Dispatcher debounce window.
    * `series_updated_confirm/4` — the same, for an edit of this and every
      following occurrence of a series or of all of them, sent at once from
      the event as it was and as the edit left it, since such a write drops
      the cached rows the debounced job would read.
    * `attendees_added/3` / `attendees_removed/3` — immediate send path for
      membership-only changes (method `:request` or `:cancel` respectively),
      from the organiser the caller names: a cached provider event read for
      the grid carries neither the organiser nor its integration. Sends
      nothing, returning `{:ok, :not_organiser}`, for an event the user only
      attends, and `{:error, reason}` when an email could not be scheduled.
      Neither writes to the organiser's own addresses or to anyone who
      declined, and a removal says so rather than that the event was
      cancelled.
    * `membership_changed/3` — the same, worked out from the event before
      and after a write that changed who attends: called once the calendar
      has accepted that write or saved it to sync later, never before; a
      saved write's emails wait for its replay.
    * `event_deleted/3` — returns `{:needs_confirmation, count}` so the caller
      knows to show a confirmation prompt; `{:ok, :no_attendees}` if there is
      nobody to notify, and `{:ok, :not_organiser}` for an event the user
      only attends, whose cancellation is not theirs to send.
    * `event_deleted_confirm/3` — sends the cancellation at once, one per
      attendee, from the event as it was, and only for an event the user
      organises. Called once the event has actually been deleted, never
      before: see its docs.
    * `pending?/1` / `cancel_pending/2` — inspection and cancellation of the
      debounced pipeline for a provider calendar event. Both take the event,
      not its id.
    * `send_pending/1` — sends the debounced updates of events at once,
      before their cached rows are deleted.

  The debounced update path is owned by `Dispatcher`. This module does
  not itself know anything about Oban.
  """

  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Integrations.Calendar.Attendee
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Meetings.AttendeeNotifications.ChangeDetector
  alias Tymeslot.Meetings.AttendeeNotifications.ChangeSummary
  alias Tymeslot.Meetings.AttendeeNotifications.Charges
  alias Tymeslot.Meetings.AttendeeNotifications.Dispatcher
  alias Tymeslot.Meetings.AttendeeNotifications.EventSnapshot
  alias Tymeslot.Meetings.AttendeeNotifications.IcalMethod
  alias Tymeslot.Meetings.AttendeeNotifications.Membership
  alias Tymeslot.Meetings.AttendeeNotifications.Recipients
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity

  @type event :: map
  @type attendee ::
          Attendee.t() | %{optional(:email) => String.t(), optional(:name) => String.t() | nil}

  # An event no write to its series answered (`:guest_entry`).
  defguardp unanswered(event)
            when not is_map_key(event, :guest_entry) or is_nil(event.guest_entry)

  @doc """
  Whether the user `user_id` organises `event`, so that its attendees may be
  told about it in their name. See `Recipients.organised_by?/2`.
  """
  @spec organised_by?(event, pos_integer()) :: boolean()
  defdelegate organised_by?(event, user_id), to: Recipients

  @spec event_created(event, [attendee]) :: {:ok, :sent | :noop}
  def event_created(_event, []), do: {:ok, :noop}

  def event_created(event, attendees) when is_list(attendees) do
    {method, sequence} =
      IcalMethod.for(:event_created, current_sequence: current_sequence(event))

    case Recipients.reject_excluded(attendees, event, user_id_for(event)) do
      [] ->
        {:ok, :noop}

      recipients ->
        # Only here is the event known to be the series as a whole: the grid
        # has just created it. A cached row can be one occurrence carrying
        # its series' rule (CalDAV sets no `recurring_event_id`), so no other
        # invitation says the event repeats.
        extra = %{event_recurrence_rule: Map.get(event, :recurrence_rule)}
        send_immediate(event, recipients, method, sequence, extra, :invited)
        {:ok, :sent}
    end
  end

  @doc """
  Holds the invitations of an event the user `owner_user_id` just created
  until it has reached the calendar, for a create saved to sync later: one to
  each of `attendees` still on the event by then (`MembershipWorker`).
  `event` names its integration and uid.

  The guests were charged as the event was asked for, before it had a uid, so
  they are recorded for it here: the job tells nobody else.
  """
  @spec event_queued(event, [attendee], pos_integer()) ::
          {:ok, :after_sync | :noop} | {:error, term}
  def event_queued(_event, [], _owner_user_id), do: {:ok, :noop}

  def event_queued(event, attendees, owner_user_id) when is_list(attendees) do
    with {:ok, _recorded} <- Charges.for_send(:invited, attendees, event, owner_user_id),
         {:ok, :scheduled} <-
           Dispatcher.schedule_membership(
             event.calendar_integration_id,
             event.uid,
             [],
             owner_user_id
           ),
         do: {:ok, :after_sync}
  end

  @spec event_updated(event, event, [attendee]) ::
          {:ok, :no_changes} | {:needs_confirmation, ChangeSummary.t()}
  def event_updated(_old_event, _new_event, []), do: {:ok, :no_changes}

  def event_updated(old_event, new_event, attendees) when is_list(attendees) do
    old_map = to_event_map(old_event, attendees)
    new_map = to_event_map(new_event, attendees)

    summary =
      ChangeDetector.diff(old_map, new_map, current_sequence: current_sequence(new_event))

    if ChangeSummary.any_changes?(summary) do
      {:needs_confirmation, summary}
    else
      {:ok, :no_changes}
    end
  end

  @doc """
  Schedules the debounced update of `event` for its attendees, once the
  user has confirmed it, unchecked: `CalendarGrid.GuestUpdate.tell/5` first
  asks `EditGuard.guest_update/3` (the event is writable and the user
  organises it) and charges the guests (`Charges`), and the job reaches only
  the addresses charged by the time it runs.
  """
  @spec event_updated_confirm(event, ChangeSummary.t(), [attendee]) ::
          {:ok, :sent} | {:error, term}
  def event_updated_confirm(event, %ChangeSummary{} = _summary, _attendees) do
    case Dispatcher.schedule_update(event_id(event), event_kind(event)) do
      {:ok, :scheduled} -> {:ok, :sent}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Sends the update of an edit of this and every following occurrence of a
  recurring series, or of all of them (`scope` `:following` or `:all`), at
  once: one email job for every attendee, carrying the event as it was and
  as the edit left it.

  Not debounced like `event_updated_confirm/3`, whose job reads the event's
  cached row when it runs: a write to a whole series drops the series' rows
  until a sync brings them back (`Tymeslot.CalendarGrid.SeriesEdit`), so
  that job would find nothing and tell nobody. This one reads nothing back.

  Call it only once the calendar has accepted the write. `original_event` is
  the occurrence the organiser edited, as it was; `updated_event` is that
  occurrence as the write answered it, which says which entry its guests hold
  (`:guest_entry`), and whose attendees are the recipients, less
  anyone who declined and the user `owner_user_id`. `{:ok, :noop}` when
  nobody is left to tell.
  """
  @spec series_updated_confirm(event, event, pos_integer(), :following | :all) ::
          {:ok, :sent | :noop} | {:error, term}
  def series_updated_confirm(original_event, updated_event, owner_user_id, scope)
      when scope in [:following, :all] do
    excluded = Recipients.excluded(updated_event, owner_user_id)

    recipients =
      (Map.get(updated_event, :attendees) || [])
      |> Enum.map(&Recipients.email/1)
      |> Enum.reject(&(is_nil(&1) or &1 in excluded))
      |> Enum.uniq()

    with :ok <- Charges.before_send(recipients, updated_event, owner_user_id),
         do:
           notify_series_updated(original_event, updated_event, recipients, owner_user_id, scope)
  end

  defp notify_series_updated(_original, _updated, [], _owner_user_id, _scope), do: {:ok, :noop}

  defp notify_series_updated(original, updated, recipients, owner_user_id, scope) do
    ical_uid = SeriesIdentity.entry_uid(updated)

    {method, sequence} =
      IcalMethod.for(:event_updated, current_sequence: sent_sequence(original, ical_uid))

    others = other_entries(scope, original, updated, sequence)

    params = %{
      user_id: owner_user_id,
      event_uid: Map.get(updated, :uid),
      ical_uid: ical_uid,
      other_entries: SeriesIdentity.to_arg(others),
      integration_id: Map.get(updated, :calendar_integration_id),
      attendee_emails: recipients,
      before_title: title_for(original),
      before_location: Map.get(original, :location),
      before_description: Map.get(original, :description),
      before_video_link: video_link_for(original),
      before_start_at: start_at_for(original),
      before_end_at: end_at_for(original),
      before_start_date: iso_date(Map.get(original, :start_date)),
      before_end_date: iso_date(Map.get(original, :end_date)),
      method: method,
      sequence: sequence,
      event: EventSnapshot.to_arg(updated),
      series: scope
    }

    case EmailScheduler.schedule_event_update_notification(params) do
      :ok ->
        record_series_update(scope, updated, {ical_uid, sequence, recipients}, others)
        {:ok, :sent}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # An email about every occurrence changes every entry of the series the
  # guest holds besides the edited occurrence's own: the one the series'
  # invitation made, and each recorded for an occurrence emailed about on
  # its own (`SeriesIdentity.moved_entries/2`), for the guests who hold it.
  # One about this occurrence and the following ones changes those of the
  # series they are once split, which only the write's answer names.
  defp other_entries(:following, _original, updated, _sequence) when unanswered(updated), do: []

  defp other_entries(_scope, original, updated, sequence) do
    original
    |> SeriesIdentity.moved_entries(updated)
    |> IcalMethod.sequenced(:event_updated, sequence)
  end

  # What the email sent is recorded, so a later one, or a cancellation, finds
  # it once the series' rows are gone. A split leaves the edited occurrence in
  # a series of its own, which only the write's answer names.
  defp record_series_update(:following, updated, _sent, _none) when unanswered(updated), do: :ok

  defp record_series_update(_scope, updated, {ical_uid, sequence, recipients}, others) do
    own = SeriesIdentity.sent_entry(updated, ical_uid, sequence)
    SeriesEntries.record(updated, [own], {:sent, recipients})
    SeriesEntries.record(updated, others, :holders)
  end

  # A cancellation of every occurrence removes every entry of the series the
  # guest holds; one of a single occurrence, that occurrence's own.
  defp cancelled_entries(:series, event, sequence),
    do:
      event
      |> SeriesIdentity.cancelled_entries()
      |> IcalMethod.sequenced(:event_deleted, sequence)

  defp cancelled_entries(_scope, _event, _sequence), do: []

  # The highest revision a guest was sent for `event`'s entry `ical_uid`:
  # the event's own, or the one an email recorded for it when higher. A
  # change of who attends advances the record alone, and a write to the whole
  # series brings the event's row back at revision 0, while the guest keeps
  # what it was last sent.
  @doc false
  @spec sent_sequence(event, String.t()) :: non_neg_integer()
  def sent_sequence(event, ical_uid),
    do: max(current_sequence(event), SeriesEntries.sent_sequence(event, ical_uid) || 0)

  @type membership_result :: Membership.result()

  @spec attendees_added(event, [attendee], pos_integer()) :: membership_result
  defdelegate attendees_added(event, new_attendees, owner_user_id), to: Membership

  @spec attendees_removed(event, [attendee], pos_integer()) :: membership_result
  defdelegate attendees_removed(event, removed_attendees, owner_user_id), to: Membership

  @doc """
  Tells the attendees a write added or removed: an invitation to every
  address `updated_event` lists that `original_event` did not, and a
  cancellation to every address `original_event` listed that
  `updated_event` does not, both from the organiser `owner_user_id` (see
  `attendees_added/3`). Addresses are compared trimmed and lower-cased.

  Call it only once the calendar has accepted the write, or saved it to
  sync later, with the event as the write found it and as it left it:
  a notice sent too early cannot be taken back (see
  `Tymeslot.Meetings.AttendeeNotifications.ReplayWait`). Working the change out
  from the two, rather than from the edit that was asked for, also tells a
  guest added by an earlier edit whose own write failed, when a later write
  carried them on.

  While the event's cached row holds a change not yet replayed to the
  calendar, the emails wait for that replay (`MembershipWorker`), and each
  side that has anyone to tell answers `{:ok, :after_sync}`. A change the
  calendar accepted while such emails still wait sends them with its own.

  With `sent_later: true`, for a job sending what was asked for earlier,
  nothing is charged and only guests already charged for the event are told
  (`Charges.for_send/4`).
  """
  @spec membership_changed(event, event, pos_integer(), keyword()) :: %{
          added: membership_result | {:ok, :after_sync},
          removed: membership_result | {:ok, :after_sync}
        }
  defdelegate membership_changed(original_event, updated_event, owner_user_id, opts \\ []),
    to: Membership

  @doc """
  Whether deleting `event` should ask the user `user_id` about telling its
  attendees: `{:needs_confirmation, count}` when it has attendees and the
  user organises it (`Recipients.organised_by?/2`).

  `{:ok, :not_organiser}` for an event someone else organises, which the
  user only attends: deleting it removes it from their calendar alone, and a
  cancellation in their name would tell the real organiser and every other
  guest that the event is off.
  """
  @spec event_deleted(event, [attendee], pos_integer()) ::
          {:ok, :no_attendees | :not_organiser} | {:needs_confirmation, non_neg_integer}
  def event_deleted(_event, [], _user_id), do: {:ok, :no_attendees}

  def event_deleted(event, attendees, user_id) when is_list(attendees) do
    if Recipients.organised_by?(event, user_id),
      do: {:needs_confirmation, length(attendees)},
      else: {:ok, :not_organiser}
  end

  @doc """
  Sends the cancellation of a deleted event to its attendees: one email per
  attendee, enqueued at once, each carrying everything it says about the
  event (title, timing, location, uid, sequence and whether the whole series
  went). Nothing is read back later, so it is sent whether or not the event's
  cached row still exists by then.

  Call it only once the calendar has deleted the event: a cancellation for
  an event still in the calendar is wrong, and one sent before a delete that
  then fails cannot be taken back.

  The guests never charged for the event are charged to the sending budget
  as the cancellation is queued. When they do not fit, it still reaches
  those already charged, such as every guest a delete charged as it was
  asked for (`Tymeslot.CalendarGrid.ScheduledDelete.schedule/4`), and is
  refused only when nobody was (`Charges.for_send/4`).

  `event` is the cached row as it was before the delete, whose attendees are
  the recipients, with the guests who hold another entry of a series deleted
  whole, less anyone who declined and the user `owner_user_id`
  (who made the delete). `scope` is `:series` when the whole series was
  deleted, which the email says, and which also cancels every other entry
  of the series the guests were sent (`SeriesIdentity.cancelled_entries/1`),
  read from the record the emails left and from the series' cached rows, so
  call it before those rows are purged; anything else cancels the one
  event. Either way the cancelled entries are forgotten
  (`SeriesEntries`). `{:ok, :noop}` when nobody is left to tell, and for an
  event someone else organises, whose cancellation is not the user's to
  send (see `event_deleted/3`).
  """
  @spec event_deleted_confirm(event, pos_integer(), :occurrence | :series) ::
          {:ok, :sent | :noop} | {:error, term}
  def event_deleted_confirm(event, owner_user_id, scope) do
    if Recipients.organised_by?(event, owner_user_id),
      do: cancel_for_attendees(event, owner_user_id, scope),
      else: {:ok, :noop}
  end

  defp cancel_for_attendees(event, owner_user_id, scope) do
    excluded = Recipients.excluded(event, owner_user_id)

    recipients =
      (Map.get(event, :attendees) || [])
      |> Enum.concat(holders(scope, event))
      |> Enum.map(&Attendee.normalise/1)
      |> Enum.reject(fn attendee ->
        email = Recipients.email(attendee)
        is_nil(email) or email in excluded
      end)
      |> Enum.uniq_by(&Recipients.email/1)

    notify_deleted(event, recipients, owner_user_id, scope)
  end

  # A guest taken off `event` alone still holds the other dates of its series,
  # which go with it.
  defp holders(:series, event) do
    for %{held_by: [_one | _more] = holders} <- SeriesIdentity.cancelled_entries(event),
        address <- holders,
        do: %{email: address}
  end

  defp holders(_scope, _event), do: []

  defp notify_deleted(_event, [], _owner_user_id, _scope), do: {:ok, :noop}

  defp notify_deleted(event, recipients, owner_user_id, scope) do
    ical_uid = SeriesIdentity.entry_uid(event)

    {method, sequence} =
      IcalMethod.for(:event_deleted, current_sequence: sent_sequence(event, ical_uid))

    extra = %{
      user_id: owner_user_id,
      series: scope == :series,
      other_entries: cancelled_entries(scope, event, sequence)
    }

    case send_immediate(event, recipients, method, sequence, extra, :charge_or_charged) do
      :ok ->
        forget_cancelled(scope, event, ical_uid)
        {:ok, :sent}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A cancelled entry is gone from the guest's calendar, so nothing later
  # moves or cancels it again.
  defp forget_cancelled(:series, event, _ical_uid), do: SeriesEntries.forget_series(event)
  defp forget_cancelled(_occurrence, event, ical_uid), do: SeriesEntries.forget(event, ical_uid)

  @doc """
  Whether a debounced job is already queued for this event.

  Takes the event rather than its id so the kind is derived from the struct:
  ids are only unique *within* a kind, so an id that matches a job of the
  other kind must not count as pending: the caller would join a stranger's
  debounce window on a numeric collision alone.
  """
  @spec pending?(event) :: boolean
  def pending?(event) do
    Dispatcher.pending?(event_id(event), event_kind(event))
  end

  @doc """
  Drops the debounced job queued for this event, the one the caller knew
  was due at `due_at` (`pending_due_at/1`): `{:ok, :cancelled}`, or, when
  none was waiting any more, `{:ok, :sent}` when that one has gone out and
  `{:ok, :none}` otherwise. See `Dispatcher.cancel_pending/3`.
  """
  @spec cancel_pending(event, DateTime.t()) :: {:ok, :cancelled | :sent | :none}
  def cancel_pending(event, %DateTime{} = due_at) do
    Dispatcher.cancel_pending(event_id(event), event_kind(event), due_at)
  end

  @doc "When the debounced job queued for this event is due, or nil when none is."
  @spec pending_due_at(event) :: DateTime.t() | nil
  def pending_due_at(event) do
    Dispatcher.pending_due_at(event_id(event), event_kind(event))
  end

  @doc """
  Sends the debounced updates queued for any of the cached rows `events` at
  once. See `Dispatcher.send_pending/2`.
  """
  @spec send_pending([ProviderCalendarEventSchema.t()]) :: :ok | {:error, term()}
  def send_pending(events), do: Dispatcher.send_pending(events, :provider_calendar_event)

  ## Internal helpers

  # `extra` overrides the defaults: the organiser a caller already knows,
  # whether a cancellation takes the whole series, a new series' rule, and the
  # further entries the email changes (`:other_entries`).
  # `charge` is how the sending budget is met (`Charges.for_send/4`). Answers
  # a refused charge (sending none) or the first failure to enqueue.
  @doc false
  @spec send_immediate(event, [attendee], atom(), non_neg_integer(), map(), atom()) ::
          :ok | {:error, term()}
  def send_immediate(event, attendees, method, sequence, extra, charge \\ :charge) do
    timing = invitation_timing(event)
    ical_uid = SeriesIdentity.entry_uid(event)
    owner_user_id = extra[:user_id] || user_id_for(event)
    others = Map.get(extra, :other_entries, [])
    extra = Map.put(extra, :other_entries, SeriesIdentity.to_arg(others))

    case Charges.for_send(charge, attendees, event, owner_user_id) do
      {:ok, []} ->
        :ok

      {:ok, attendees} ->
        attendees
        |> schedule_each(event, timing, ical_uid, method, sequence, extra)
        |> tap(fn
          :ok ->
            entry = SeriesIdentity.sent_entry(event, ical_uid, sequence)
            told = if method == :cancel, do: :cancelled, else: :sent
            addresses = Enum.map(attendees, &Recipients.email/1)
            SeriesEntries.record(event, [entry | others], {told, addresses})

          _failed ->
            :ok
        end)

      refused ->
        refused
    end
  end

  defp schedule_each(attendees, event, timing, ical_uid, method, sequence, extra) do
    attendees
    |> Enum.map(fn attendee ->
      EmailScheduler.schedule_calendar_invitation(
        timing
        |> Map.merge(%{
          user_id: user_id_for(event),
          attendee_email: Map.get(attendee, :email),
          event_title: title_for(event),
          event_uid: Map.get(event, :uid),
          ical_uid: ical_uid,
          event_location: Map.get(event, :location),
          event_video_link: video_link_for(event),
          event_description: Map.get(event, :description),
          method: method,
          sequence: sequence
        })
        |> Map.merge(extra)
      )
    end)
    |> Enum.find(:ok, &match?({:error, _reason}, &1))
  end

  # An all-day event has dates and no instants, so it travels as dates; the
  # instants stay in the args as nil because the job requires the keys.
  defp invitation_timing(%{all_day: true, start_date: %Date{} = start_date, end_date: end_date}) do
    %{
      all_day: true,
      event_start_date: Date.to_iso8601(start_date),
      event_end_date: Date.to_iso8601(end_date),
      event_start_at: nil,
      event_end_at: nil
    }
  end

  defp invitation_timing(event) do
    %{event_start_at: iso(start_at_for(event)), event_end_at: iso(end_at_for(event))}
  end

  defp to_event_map(event, attendees) do
    %{
      title: title_for(event),
      starts_at: start_at_for(event),
      ends_at: end_at_for(event),
      start_date: Map.get(event, :start_date),
      end_date: Map.get(event, :end_date),
      location: Map.get(event, :location),
      description: Map.get(event, :description),
      video_link: video_link_for(event),
      attendees: attendees
    }
  end

  defp title_for(event), do: Map.get(event, :summary) || Map.get(event, :title)

  defp start_at_for(event),
    do: Map.get(event, :start_at) || Map.get(event, :start_time)

  defp end_at_for(event),
    do: Map.get(event, :end_at) || Map.get(event, :end_time)

  defp video_link_for(%ProviderCalendarEventSchema{video_link: url}), do: url

  defp video_link_for(event),
    do: Map.get(event, :video_link) || Map.get(event, :attendee_video_url)

  defp current_sequence(event), do: Map.get(event, :ical_sequence, 0) || 0

  defp event_id(%{id: id}) when is_integer(id), do: id

  defp event_kind(%ProviderCalendarEventSchema{}), do: :provider_calendar_event

  defp user_id_for(%{organizer_user_id: id}) when is_integer(id), do: id
  defp user_id_for(%{calendar_integration: %{user_id: id}}) when is_integer(id), do: id
  defp user_id_for(_event), do: nil

  defp iso_date(%Date{} = date), do: Date.to_iso8601(date)
  defp iso_date(_none), do: nil

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp iso(%NaiveDateTime{} = ndt), do: NaiveDateTime.to_iso8601(ndt)
  defp iso(other) when is_binary(other), do: other
end
