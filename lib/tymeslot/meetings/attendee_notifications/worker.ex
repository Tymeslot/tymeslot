defmodule Tymeslot.Meetings.AttendeeNotifications.Worker do
  @moduledoc """
  Runs at the end of the 2-minute debounce window. Re-reads the current event
  state, re-diffs it against `last_notified_state`, and either dispatches a
  single batched notification email reflecting the aggregated delta or no-ops
  if the effective diff is empty.

  Nothing seeds `last_notified_state` when an event is created or synced, so
  the first run for any event diffs against an empty baseline.
  `LastNotifiedState.to_event/2` owns what that means (see its docs), and
  the baseline is written only *after* a successful dispatch, never before
  the diff that decides who to notify.

  An empty baseline is fine for *deciding* to notify and useless for
  *describing* the change, since every `before_*` value comes out nil. The
  dispatch therefore flags it as a first notification, so the email states
  the event's current details instead of announcing, say, a title changed
  from nothing.

  On successful dispatch, the event's `last_notified_state` is updated to the
  current serialised snapshot and `ical_sequence` is bumped via
  `ChangeSummary.next_sequence`. The whole read/dispatch/persist path runs
  inside a `Repo.transaction/1` so a failing step rolls back and the next
  Oban retry sees the same starting state.

  ## Changes saved to sync later

  An edit made while a CalDAV server could not be reached is saved on the
  cached row and replayed on a later sync. Until that replay succeeds the
  job does not run: it snoozes (`ReplayWait`), so the attendees hear about
  the change once the calendar holds it, and hear about it once, diffed
  against the baseline as usual, however many edits were saved meanwhile.

  ## Deletes

  Only updates come through here. A deleted event has no row left to re-read,
  so its cancellation is sent at once from the cached row as the delete
  succeeds (`AttendeeNotifications.event_deleted_confirm/3`). A `"delete"` job
  enqueued before that carries nothing but the event's id: its row is gone
  once the delete succeeded, and still there only when the delete did not
  happen, so either way there is nothing it may send, and it completes
  without sending.
  """

  use Oban.Worker, queue: :emails, max_attempts: 5

  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Meetings.AttendeeNotifications.ChangeDetector
  alias Tymeslot.Meetings.AttendeeNotifications.ChangeSummary
  alias Tymeslot.Meetings.AttendeeNotifications.Charges
  alias Tymeslot.Meetings.AttendeeNotifications.ExchangeNotes
  alias Tymeslot.Meetings.AttendeeNotifications.IcalMethod
  alias Tymeslot.Meetings.AttendeeNotifications.LastNotifiedState
  alias Tymeslot.Meetings.AttendeeNotifications.Recipients
  alias Tymeslot.Meetings.AttendeeNotifications.ReplayWait
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity
  alias Tymeslot.Repo

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"action" => "delete"} = args}) do
    Logger.info("AttendeeNotifications.Worker skipped a legacy delete job",
      event_id: args["event_id"],
      kind: args["kind"],
      action: "delete"
    )

    :ok
  end

  def perform(%Oban.Job{args: %{"event_id" => id, "kind" => kind, "action" => action}} = job) do
    # A missing event is left to `run/4`, which reports it.
    event =
      case load_event(id, kind) do
        {:ok, event} -> event
        {:error, :not_found} -> nil
      end

    if event && ReplayWait.awaiting_replay?(event) do
      ReplayWait.wait(job)
    else
      # Read before the transaction, which must not wait for a calendar server.
      notes = event && event |> ExchangeNotes.source() |> ExchangeNotes.read(user_id_for(event))
      txn_result = Repo.transaction(fn -> do_run(id, kind, action, notes) end)
      handle_result(txn_result, id, kind, action)
    end
  end

  defp do_run(id, kind, action, notes) do
    case run(id, kind, action, notes) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp handle_result({:ok, _result}, _id, _kind, _action), do: :ok

  defp handle_result({:error, :not_found}, id, kind, action) do
    Logger.info("AttendeeNotifications.Worker skipped — event not found",
      event_id: id,
      kind: kind,
      action: action
    )

    :ok
  end

  defp handle_result({:error, reason}, id, kind, action) do
    Logger.error("AttendeeNotifications.Worker failed",
      event_id: id,
      kind: kind,
      action: action,
      reason: LogFormat.reason(reason)
    )

    {:error, reason}
  end

  defp run(id, kind, action, notes) do
    with {:ok, event} <- load_event(id, kind) do
      event = ExchangeNotes.put(event, notes)
      action_atom = String.to_existing_atom(action)
      current = current_event_map(event)
      baseline = LastNotifiedState.to_event(event.last_notified_state, current)
      summary = ChangeDetector.diff(baseline, current, current_sequence: event.ical_sequence)

      if ChangeSummary.any_changes?(summary) do
        # The baseline advances only once the notification is enqueued: a
        # failed enqueue rolls the transaction back, so the retry diffs
        # against the same baseline and announces the change after all.
        case dispatch(event, summary) do
          {:ok, sequence} -> persist_new_baseline(event, current, sequence)
          :none_charged -> :ok
          {:error, reason} -> {:error, reason}
        end
      else
        log_noop(event, action_atom)
        :ok
      end
    end
  end

  defp load_event(id, "provider_calendar_event") when is_integer(id),
    do: fetch_provider_event(id)

  defp load_event(id, "provider_calendar_event") when is_binary(id) do
    case Integer.parse(id) do
      {int_id, ""} -> fetch_provider_event(int_id)
      _other -> {:error, :not_found}
    end
  end

  defp load_event(_id, _kind), do: {:error, :not_found}

  # Preload :calendar_integration so user_id_for/1 can resolve the owning
  # user — the enqueued EmailWorker job needs a concrete user_id to look up
  # the organiser's address in IntegrationEmails.
  defp fetch_provider_event(id) do
    with {:ok, event} <- ProviderCalendarEventQueries.fetch(id) do
      {:ok, Repo.preload(event, :calendar_integration)}
    end
  end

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
  defp dispatch(event, %ChangeSummary{retained_attendees: retained}) do
    ical_uid = SeriesIdentity.entry_uid(event)
    held = max(event.ical_sequence, SeriesEntries.sent_sequence(event, ical_uid) || 0)
    {method, sequence} = IcalMethod.for(:event_updated, current_sequence: held)

    owner_user_id = user_id_for(event)
    excluded = Recipients.excluded(event, owner_user_id)

    addressed =
      retained
      |> Enum.reject(fn attendee -> Recipients.email(attendee) in excluded end)
      |> Enum.map(&Map.get(&1, :email))
      |> Enum.reject(&is_nil/1)

    case Charges.charged(addressed, event, owner_user_id) do
      [] when addressed != [] ->
        :none_charged

      recipient_emails ->
        with :ok <- dispatch_to(recipient_emails, event, ical_uid, method, sequence),
             do: {:ok, sequence}
    end
  end

  # One job for the whole recipient list, which is what the handler on the
  # other end expects (`attendee_emails` is a list it maps over). Returns the
  # scheduler's result, so a failed enqueue fails the run.
  defp dispatch_to([], _event, _ical_uid, _method, _sequence), do: :ok

  defp dispatch_to(recipient_emails, event, ical_uid, method, sequence) do
    with :ok <- schedule(recipient_emails, event, ical_uid, method, sequence) do
      SeriesEntries.record(event, [
        event |> SeriesIdentity.timing() |> Map.merge(%{uid: ical_uid, sequence: sequence})
      ])
    end
  end

  defp schedule(recipient_emails, event, ical_uid, method, sequence) do
    event
    |> announced_notes()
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

  # The cached event the email is written from lacks them (`ExchangeNotes`).
  defp announced_notes(event) do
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

  defp log_noop(event, action_atom) do
    Logger.info("AttendeeNotifications.Worker no-op",
      event_id: event.id,
      action: action_atom,
      reason: "diff empty"
    )

    :ok
  end
end
