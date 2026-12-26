defmodule Tymeslot.Meetings.AttendeeNotifications.ChangeNotice do
  @moduledoc """
  The one notice a debounced update of a cached calendar event comes to: the
  event diffed against what its guests were last told
  (`last_notified_state`), queued as a single email job for all of them, or
  nothing when the diff is empty.

  Nothing seeds `last_notified_state` when an event is created or synced, so
  the first notice for any event diffs against an empty baseline.
  `LastNotifiedState.to_event/2` owns what that means (see its docs), and
  the baseline is written only *after* a successful dispatch, never before
  the diff that decides who to notify.

  An empty baseline is fine for *deciding* to notify and useless for
  *describing* the change, since every `before_*` value comes out nil. The
  dispatch therefore flags it as a first notification, so the email states
  the event's current details instead of announcing, say, a title changed
  from nothing.

  A guest invited later joins the baseline as the invitation goes out, and one
  removed leaves it (`guests_told/2`). A notice of nothing but what their
  invitation already said is not sent to them.

  On successful dispatch, the event's `last_notified_state` is updated to the
  current serialised snapshot and `ical_sequence` is bumped via
  `ChangeSummary.next_sequence`.
  """

  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Meetings.AttendeeNotifications.ChangeDetector
  alias Tymeslot.Meetings.AttendeeNotifications.ChangeSummary
  alias Tymeslot.Meetings.AttendeeNotifications.Charges
  alias Tymeslot.Meetings.AttendeeNotifications.EventSnapshot
  alias Tymeslot.Meetings.AttendeeNotifications.ExchangeNotes
  alias Tymeslot.Meetings.AttendeeNotifications.IcalMethod
  alias Tymeslot.Meetings.AttendeeNotifications.LastNotifiedState
  alias Tymeslot.Meetings.AttendeeNotifications.Recipients
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity
  alias Tymeslot.Repo

  require Logger

  @doc """
  The notes the notice of `event` states where its cached row lacks them
  (`ExchangeNotes`). Read before the transaction `send/3` runs in, which
  must not wait for a calendar server.
  """
  @spec read_notes(ProviderCalendarEventSchema.t()) :: String.t() | nil
  def read_notes(event),
    do: event |> ExchangeNotes.source() |> ExchangeNotes.read(user_id_for(event))

  @doc """
  Sends the notice of what changed on `event`, a cached row with its calendar
  integration loaded, since its guests were last told, and records what they
  were told. `notes` is what `read_notes/1` answered.

  `source` is where the email job reads the event: its `:cached_row`, or the
  `:snapshot` of it the job carries (`EventSnapshot`), for a row about to be
  deleted.

  Call it in a transaction, rolled back on an error.
  """
  @spec send(ProviderCalendarEventSchema.t(), String.t() | nil, :cached_row | :snapshot) ::
          :ok | {:error, term()}
  def send(event, notes, source) do
    :ok = lock(event)
    stored = ProviderCalendarEventQueries.notification_baseline(event.id) || %{}
    event = event |> Map.merge(stored) |> ExchangeNotes.put(notes)
    current = current_event_map(event)
    baseline = LastNotifiedState.to_event(event.last_notified_state, current)
    summary = ChangeDetector.diff(baseline, current, current_sequence: event.ical_sequence)

    if ChangeSummary.any_changes?(summary) do
      told = told_already(event.last_notified_state, current)

      # The baseline advances only once the notification is enqueued: a
      # failed enqueue rolls the transaction back, so the retry diffs
      # against the same baseline and announces the change after all.
      case dispatch(event, summary, told, source) do
        {:ok, sequence} -> persist_new_baseline(event, current, sequence)
        :none_charged -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      log_noop(event)
    end
  end

  @doc """
  Records in the baseline of `event` that an invitation or a cancellation
  reached guests on its own (`LastNotifiedState.guests_told/3`). Call it once
  that email is queued. Nothing is recorded for an event that is not cached.

  An invitation to an Exchange event states notes its cached row lacks
  (`ExchangeNotes`). They are recorded as those the guests were last told: where
  they have changed since, the next notice reaches the new guest as well.
  """
  @spec guests_told(map(), {:sent | :cancelled, [String.t()]}) :: :ok
  def guests_told(%{calendar_integration_id: integration_id, uid: uid} = event, told)
      when is_integer(integration_id) and is_binary(uid) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        :ok = lock(event)

        case ProviderCalendarEventQueries.get_by_uid(integration_id, uid) do
          {:ok, row} -> record_told(row, told)
          {:error, :not_found} -> :ok
        end
      end)

    :ok
  end

  def guests_told(_not_cached, _told), do: :ok

  defp record_told(%{last_notified_state: state} = row, told) do
    said = row |> ExchangeNotes.put(state["description"]) |> current_event_map()

    ProviderCalendarEventQueries.put_last_notified_state(
      row.id,
      LastNotifiedState.guests_told(state, said, told)
    )
  end

  @doc """
  Has any other notice about `event` wait until the caller's transaction ends.
  Each writes the baseline back whole, so the second has to start from what the
  first one left. Called before anything else a notice locks, so that two of
  them cannot wait for each other.
  """
  @spec lock(map()) :: :ok
  def lock(%{calendar_integration_id: integration_id, uid: uid})
      when is_integer(integration_id) and is_binary(uid),
      do: ProviderCalendarEventQueries.lock_guest_notices(integration_id, uid)

  def lock(_not_cached), do: :ok

  # Normalises both single-attendee meetings and multi-attendee provider events
  # into the shape ChangeDetector expects: `:title`, `:starts_at`, `:ends_at`,
  # `:start_date`, `:end_date` (an all-day event's timing; meetings have none),
  # `:location`, `:description`, `:video_link`, and an `:attendees` list of
  # `%{email: ...}` maps.
  defp current_event_map(event) do
    %{
      title: Map.get(event, :summary) || Map.get(event, :title),
      starts_at: Map.get(event, :start_at) || Map.get(event, :start_time),
      ends_at: Map.get(event, :end_at) || Map.get(event, :end_time),
      start_date: Map.get(event, :start_date),
      end_date: Map.get(event, :end_date),
      location: Map.get(event, :location),
      description: Map.get(event, :description),
      video_link: Map.get(event, :video_link) || Map.get(event, :attendee_video_url),
      attendees: normalise_attendees(event)
    }
  end

  defp normalise_attendees(%{attendees: list}) when is_list(list) do
    Enum.map(list, &normalise_attendee/1)
  end

  defp normalise_attendees(%{attendee_email: email}) when is_binary(email) and email != "" do
    [%{email: email}]
  end

  defp normalise_attendees(_event), do: []

  defp normalise_attendee(%{email: email}) when is_binary(email), do: %{email: email}
  defp normalise_attendee(%{"email" => email}) when is_binary(email), do: %{email: email}
  defp normalise_attendee(other) when is_map(other), do: other

  # The guests whose invitation described the event as it is now.
  defp told_already(state, current) do
    for {addresses, said} <- LastNotifiedState.invited(state),
        said = %{said | attendees: current.attendees},
        not ChangeSummary.any_changes?(ChangeDetector.diff(said, current, current_sequence: 0)),
        address <- addresses,
        do: address
  end

  # Sent above the revision the guest holds for the entry: the event's own,
  # or the one recorded for it when higher, as after a write to the whole
  # series, which brings the row back at revision 0. Answers that revision.
  #
  # Only the addresses the organiser was charged for reach it: anyone a sync
  # added since the update was asked for was never charged, and nothing is
  # charged here, where the owner can no longer be told of a refusal. When
  # that leaves nobody of those it was for, `:none_charged`: nothing is sent
  # and the baseline stays, so the next notice the organiser asks for, which
  # charges them, announces this change too.
  defp dispatch(event, %ChangeSummary{retained_attendees: retained}, told, source) do
    ical_uid = SeriesIdentity.entry_uid(event)
    held = max(event.ical_sequence, SeriesEntries.sent_sequence(event, ical_uid) || 0)
    {method, sequence} = IcalMethod.for(:event_updated, current_sequence: held)

    owner_user_id = user_id_for(event)
    excluded = Recipients.excluded(event, owner_user_id)

    addressed =
      retained
      |> Enum.reject(fn attendee ->
        email = Recipients.email(attendee)
        email in excluded or email in told
      end)
      |> Enum.map(&Map.get(&1, :email))
      |> Enum.reject(&is_nil/1)

    case Charges.charged(addressed, event, owner_user_id) do
      [] when addressed != [] ->
        :none_charged

      recipient_emails ->
        with :ok <- dispatch_to(recipient_emails, event, ical_uid, method, sequence, source),
             do: {:ok, sequence}
    end
  end

  # One job for the whole recipient list, which is what the handler on the
  # other end expects (`attendee_emails` is a list it maps over). Returns the
  # scheduler's result, so a failed enqueue fails the run.
  defp dispatch_to([], _event, _ical_uid, _method, _sequence, _source), do: :ok

  defp dispatch_to(recipient_emails, event, ical_uid, method, sequence, source) do
    with :ok <- schedule(recipient_emails, event, ical_uid, method, sequence, source) do
      told = {:sent, Enum.map(recipient_emails, &Recipients.email(%{email: &1}))}
      SeriesEntries.record(event, [SeriesIdentity.sent_entry(event, ical_uid, sequence)], told)
    end
  end

  defp schedule(recipient_emails, event, ical_uid, method, sequence, source) do
    event
    |> announced(source)
    |> Map.merge(%{
      user_id: user_id_for(event),
      event_uid: event.uid,
      ical_uid: ical_uid,
      integration_id: integration_id_for(event),
      attendee_emails: recipient_emails,
      before_title: last_state_string(event, "title"),
      before_location: last_state_string(event, "location"),
      before_description: last_state_string(event, "description"),
      before_video_link: last_state_string(event, "video_link"),
      before_start_at: last_state_datetime(event, "starts_at"),
      before_end_at: last_state_datetime(event, "ends_at"),
      before_start_date: last_state_string(event, "start_date"),
      before_end_date: last_state_string(event, "end_date"),
      first_notification: LastNotifiedState.empty?(event.last_notified_state),
      method: method,
      sequence: sequence
    })
    |> EmailScheduler.schedule_event_update_notification()
  end

  defp announced(event, :snapshot), do: %{event: EventSnapshot.to_arg(event)}

  # The cached event the email is written from lacks them (`ExchangeNotes`).
  defp announced(event, :cached_row) do
    if ExchangeNotes.exchange?(event), do: %{event_description: event.description}, else: %{}
  end

  defp user_id_for(%{organizer_user_id: id}) when is_integer(id), do: id
  defp user_id_for(%{calendar_integration: %{user_id: id}}) when is_integer(id), do: id
  defp user_id_for(_event), do: nil

  defp integration_id_for(%{calendar_integration_id: id}) when is_integer(id), do: id
  defp integration_id_for(_event), do: nil

  defp last_state_string(%{last_notified_state: state}, key) when is_map(state),
    do: Map.get(state, key)

  defp last_state_datetime(%{last_notified_state: state}, key) when is_map(state) do
    parse_iso_datetime(Map.get(state, key))
  end

  defp parse_iso_datetime(nil), do: nil

  defp parse_iso_datetime(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> dt
      _error -> nil
    end
  end

  defp persist_new_baseline(event, current, new_sequence) do
    new_state = LastNotifiedState.serialise(current, current.attendees)

    case update_baseline(event, new_state, new_sequence) do
      {:ok, _updated} -> :ok
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp update_baseline(%ProviderCalendarEventSchema{} = event, state, sequence),
    do: ProviderCalendarEventQueries.update_notification_baseline(event, state, sequence)

  defp log_noop(event) do
    Logger.info("Attendee notice skipped",
      event_id: event.id,
      reason: "diff empty"
    )

    :ok
  end
end
