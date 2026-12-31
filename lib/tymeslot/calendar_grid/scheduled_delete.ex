defmodule Tymeslot.CalendarGrid.ScheduledDelete do
  @moduledoc """
  Deletes made from the calendar, run once their undo window has passed.

  `schedule/4` stores a delete as a `Tymeslot.Workers.CalendarEventDeleteWorker`
  job due `undo_delay/0` seconds later (or at once, `delay: 0`, for a delete
  the organiser confirmed because it tells someone) and answers the job's id
  as the delete's token. The calendar hides the event meanwhile. Undo is
  `cancel/2`, which cancels the job only while it is still waiting, so a
  delete is either cancelled before anything reaches the calendar or run,
  never both. A job outlives the tab that scheduled it, so closing the tab
  inside the window still deletes the event.

  The job deletes what the cached row says when it runs, so an edit made in
  another tab during the window is deleted too.

  Both ends ask `EditGuard.write_gates/3`: `schedule/4` refuses an event the
  organiser may not change before anything is stored, and when it runs
  (`perform/1`) the delete goes through `EventDeletion.delete_event/4`,
  which asks the gates again, since the calendar may have been disconnected
  or a seat booked during the window; a refusal then is reported as
  `{:failed, reason}`. The outcome is
  broadcast on the organiser's calendar topic as
  `{:calendar_delete_result, user_id, token, outcome}`: `:deleted`;
  `{:deleted, :cancel_failed}` when the event is gone but its linked meeting
  could not be cancelled, or `{:deleted, :attendees_not_notified}` when it is
  gone but the attendees it was meant to tell could not be; `{:queued, reason}`
  when the delete will be replayed on the next sync, or `{:failed, reason}`.
  Only a calendar on screen says anything about the broadcast, so every
  outcome but `:deleted` also goes to one page of the organiser
  (`Tymeslot.CalendarGrid.WriteReports.report/3`), as
  `{:calendar_delete_outcome, outcome, notify_attendees?}`.

  A rate-limited or circuit-open delete snoozes instead of failing, and both
  kinds of snooze count towards one cap of five snoozes, after which the
  delete is reported as failed. An event that is already gone counts as
  deleted; `EventDeletion` is what tells it from one moved to another
  calendar, whose delete is `{:failed, :not_found}`, and from one the
  calendar could not say either way about, `{:failed, :unconfirmed}`,
  whatever stopped the lookup. A lookup stopped by a failure that may pass is
  retried or snoozed as a delete is, and reported as `:unconfirmed` once it
  gives up. Both failures ask for a sync of the calendar the event was cached
  under, so the grid shows the event where it now is, or drops it if it is
  gone.

  The cached row can also have come to stand for another copy of the same
  meeting during the window, one in the calendar of somebody else attending it.
  That is not the event the organiser deleted, so it is left alone. Theirs is
  deleted where it can be addressed without the row
  (`EventDeletion.delete_event/4`); otherwise it is looked for by the job's ref,
  as below, and one found is `{:failed, :another_copy}`, as is one a job without
  a ref cannot look for.

  An event whose cached row is gone by the time the job runs is not taken
  for deleted on that alone: a sync during the window drops the row of an
  event moved to another calendar just as it drops a deleted one's. The job
  carries the ref its delete would look the event up by after a 404
  (`DeletionAddress.lookup_ref/2`, from the row as it was at `schedule/4`,
  the start that narrows the search included), and looks: an event found is
  `{:failed, :not_found}`, as above, and one found nowhere is `:deleted`,
  which is also what an earlier attempt of the same job that deleted it
  leaves behind.
  """

  require Logger

  alias Tymeslot.CalendarGrid.DeletionAddress
  alias Tymeslot.CalendarGrid.EditGuard
  alias Tymeslot.CalendarGrid.EventDeletion
  alias Tymeslot.CalendarGrid.Freshness
  alias Tymeslot.CalendarGrid.ScheduledDeleteQueries
  alias Tymeslot.CalendarGrid.WriteReports
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence
  alias Tymeslot.Integrations.Calendar.SyncBroadcast
  alias Tymeslot.Meetings.AttendeeNotifications.Charges
  alias Tymeslot.Workers.CalendarEventDeleteWorker
  alias Tymeslot.Workers.RetryHelpers

  @undo_delay 12
  @default_snooze 60
  @max_snooze 600

  @max_snoozes 5

  # The failures that may pass on their own, as the providers report them: a
  # request or the connection timing out, a server failing or refusing for the
  # moment (`{:http_error, status}` is the CalDAV shape for a status it has no
  # name for), or a token endpoint refusing a refresh without naming a cause, so
  # that the delete was never sent. Everything else is a refusal or a missing
  # address, and says the same thing next time.
  @transient [
    :timeout,
    :network_error,
    :server_error,
    :service_unavailable,
    :server_unresponsive,
    :token_refresh_refused
  ]

  # What addresses an event for `EventDeletion`.
  @address_fields [
    :uid,
    :provider,
    :calendar_integration_id,
    :provider_event_id,
    :provider_calendar_id,
    :recurring_event_id,
    :recurrence_rule
  ]

  # The fields of a `CalendarEvents.lookup_ref/2` ref, by their key in the
  # job's args.
  @lookup_fields Map.new(
                   [:uid, :ical_uid, :provider_event_id, :calendar_id, :series_master_id, :start],
                   &{Atom.to_string(&1), &1}
                 )

  @type token :: pos_integer()
  @type outcome ::
          :deleted
          | {:deleted, :cancel_failed | :attendees_not_notified}
          | {:queued, term()}
          | {:failed, term()}

  @doc "Seconds between a delete and its run, while Undo can cancel it."
  @spec undo_delay() :: pos_integer()
  def undo_delay, do: @undo_delay

  @doc """
  Schedules the delete of `event` in `scope` for `user_id`. Options:
  `delay` (seconds, default `undo_delay/0`), `notify_attendees`
  (default `false`) and `tab` (the browser tab that asked, kept with the
  job so only that tab offers Undo again after a reload; see `pending/1`).
  An event `EditGuard.write_gates/3` refuses is refused with its reason, and
  nothing is scheduled. So is a delete that tells the attendees when those
  the organiser never invited through Tymeslot do not fit their sending
  budget (`AttendeeNotifications.Charges.charge/3`, on the cached row the
  delete reads), with `{:error, :sending_limit, message}`.
  """
  @spec schedule(pos_integer(), map(), EventDeletion.scope(), keyword()) ::
          {:ok, token()} | {:error, term()} | {:error, :sending_limit, String.t()}
  def schedule(user_id, event, scope, opts \\ []) when scope in [:occurrence, :series] do
    with :ok <- EditGuard.write_gates(user_id, event, :delete),
         :ok <- charge_notice(user_id, event, Keyword.get(opts, :notify_attendees, false)),
         do: insert(user_id, event, scope, opts)
  end

  defp charge_notice(user_id, event, true) do
    stored = Occurrence.cached_row(event)
    Charges.charge(stored, List.wrap(Map.get(stored, :attendees)), user_id)
  end

  defp charge_notice(_user_id, _event, false), do: :ok

  # Nil for an event its delete could not address, which `EventDeletion`
  # refuses when the job runs. The args are JSON, so the start the ref
  # carries is stored as ISO 8601 text, and `job_ref/1` reads it back.
  defp lookup(event, scope) do
    case DeletionAddress.lookup_ref(event, scope) do
      {:ok, %{start: %Date{} = date} = ref} -> %{ref | start: Date.to_iso8601(date)}
      {:ok, %{start: %DateTime{} = start} = ref} -> %{ref | start: DateTime.to_iso8601(start)}
      {:ok, ref} -> ref
      {:error, _unaddressable} -> nil
    end
  end

  defp insert(user_id, event, scope, opts) do
    delay = Keyword.get(opts, :delay, @undo_delay)

    args =
      event
      |> Map.take(@address_fields)
      |> Map.merge(%{
        user_id: user_id,
        scope: scope,
        notify_attendees: Keyword.get(opts, :notify_attendees, false),
        undoable: delay > 0,
        tab: Keyword.get(opts, :tab),
        lookup: lookup(event, scope)
      })

    case args |> CalendarEventDeleteWorker.new(schedule_in: delay) |> Oban.insert() do
      {:ok, %Oban.Job{id: id}} ->
        # The other tabs hear whether it tells the attendees, so a delete
        # queued for the next sync says there too that they were not told.
        SyncBroadcast.broadcast_delete_scheduled(
          user_id,
          id,
          event |> Map.take(@address_fields) |> Map.put(:notify_attendees, args.notify_attendees),
          scope
        )

        {:ok, id}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Cancels the delete `token` of `user_id` if it has not started, and tells
  the organiser's other calendars. `{:error, :cancelled}` when it was already
  cancelled (from another tab), `{:error, :too_late}` when it is running, has
  run, or is not the organiser's.
  """
  @spec cancel(pos_integer(), token()) :: :ok | {:error, :cancelled | :too_late}
  def cancel(user_id, token) do
    if ScheduledDeleteQueries.cancel_waiting(CalendarEventDeleteWorker, token, user_id) do
      SyncBroadcast.broadcast_delete_cancelled(user_id, token)
    else
      case ScheduledDeleteQueries.state(CalendarEventDeleteWorker, token, user_id) do
        "cancelled" -> {:error, :cancelled}
        _running_done_or_unknown -> {:error, :too_late}
      end
    end
  end

  @doc """
  The user's deletes that are still waiting, running or retrying, for a
  surface to hide their events and offer Undo again after a reload. Each entry
  carries the `token` Undo takes, the address the delete was scheduled with,
  its `scope`, when it is due, the `tab` that scheduled it (`nil` when
  none was named, as for a job stored before tabs were) and whether it tells
  the attendees (`notify_attendees?`). `undoable?` is false for a delete that was
  confirmed (it tells someone, so it was scheduled with no undo window) and
  while a job is running or retrying. A silent delete a rate limit snoozed
  is back in `scheduled` and still undoable, which is harmless: nothing has
  reached the calendar yet.
  """
  @spec pending(pos_integer()) :: [map()]
  def pending(user_id) do
    CalendarEventDeleteWorker
    |> ScheduledDeleteQueries.waiting(user_id)
    |> Enum.map(fn %Oban.Job{id: id, args: args, scheduled_at: scheduled_at, state: state} ->
      args
      |> event_from()
      |> Map.merge(%{
        token: id,
        scope: scope(args),
        scheduled_at: scheduled_at,
        tab: Map.get(args, "tab"),
        notify_attendees?: Map.get(args, "notify_attendees") == true,
        undoable?: Map.get(args, "undoable") != false and state in ["scheduled", "available"]
      })
    end)
  end

  @doc """
  Runs the delete its job describes and broadcasts the outcome. A rate-limited
  delete snoozes. A failure the delete was not queued for and that may pass
  (a timeout, a server error) is retried by Oban, and reported only on the
  last attempt; every other outcome is reported at once. A failure is always
  logged.
  """
  @spec perform(Oban.Job.t()) :: :ok | {:snooze, pos_integer()} | {:error, term()}
  def perform(%Oban.Job{id: token, args: %{"user_id" => user_id} = args} = job) do
    case run(user_id, args) do
      {:snooze, reason, seconds} ->
        snooze_or_give_up(job, reason, seconds)

      {:retry, reason} when job.attempt < job.max_attempts ->
        {:error, reason}

      {:retry, reason} ->
        report(user_id, token, args, {:failed, reason})

      outcome ->
        report(user_id, token, args, outcome)
    end
  end

  # Oban counts each snooze in `meta["snoozed"]`.
  defp snooze_or_give_up(%Oban.Job{id: token, args: args, meta: meta}, reason, seconds) do
    if Map.get(meta, "snoozed", 0) >= @max_snoozes,
      do: report(args["user_id"], token, args, {:failed, reason}),
      else: {:snooze, seconds}
  end

  defp report(user_id, token, args, outcome) do
    with {:failed, reason} <- outcome do
      Logger.warning("Scheduled calendar delete failed",
        user_id: user_id,
        calendar_integration_id: args["calendar_integration_id"],
        reason: LogFormat.reason(reason)
      )
    end

    if outcome in [{:failed, :not_found}, {:failed, :another_copy}, {:failed, :unconfirmed}],
      do: Freshness.request_sync(user_id, args["calendar_integration_id"])

    SyncBroadcast.broadcast_delete_result(user_id, token, outcome)

    WriteReports.report(
      user_id,
      {:delete, token},
      {:calendar_delete_outcome, outcome, args["notify_attendees"] == true}
    )
  end

  defp run(user_id, args) do
    event = event_from(args)

    if still_cached?(event, scope(args)),
      do: delete(user_id, event, args),
      else: locate(user_id, event, args)
  rescue
    error ->
      Logger.error("Scheduled calendar delete crashed",
        user_id: user_id,
        error: LogFormat.reason(error)
      )

      {:failed, :crashed}
  end

  # A series delete goes by the series' address, so it still has work to do
  # while any row of the series is cached, whichever occurrence was clicked.
  defp still_cached?(event, :series) do
    case Occurrence.series_address(event) do
      {:ok, address} ->
        ScheduledDeleteQueries.series_row_exists?(event.calendar_integration_id, address)

      {:error, _unaddressable} ->
        row_cached?(event)
    end
  end

  defp still_cached?(event, _occurrence), do: row_cached?(event)

  defp row_cached?(event),
    do:
      match?(
        {:ok, _row},
        ProviderCalendarEventQueries.get_by_uid(event.calendar_integration_id, event.uid)
      )

  # The row is gone, which says nothing on its own (see the moduledoc). A job
  # with no ref has only the absence to go on.
  defp locate(user_id, event, %{"lookup" => %{} = lookup}) do
    case CalendarEvents.locate(job_ref(lookup), {event.calendar_integration_id, user_id}) do
      :gone ->
        :deleted

      :found ->
        {:failed, :not_found}

      {:unconfirmed, cause} ->
        Logger.warning("Scheduled calendar delete could not locate the event",
          user_id: user_id,
          calendar_integration_id: event.calendar_integration_id,
          reason: LogFormat.reason(cause)
        )

        unconfirmed(cause, event)
    end
  end

  defp locate(_user_id, _event, _args), do: :deleted

  # Another copy in the row says nothing about this one, so a job with no ref
  # cannot tell that it is gone.
  defp locate_own(user_id, event, %{"lookup" => %{}} = args) do
    with {:failed, :not_found} <- locate(user_id, event, args), do: {:failed, :another_copy}
  end

  defp locate_own(_user_id, _event, _args), do: {:failed, :another_copy}

  # A job stored without a start, or with one that does not parse, is looked
  # for over the provider's whole search window.
  defp job_ref(lookup) do
    ref =
      lookup
      |> Map.take(Map.keys(@lookup_fields))
      |> Map.new(fn {k, v} -> {@lookup_fields[k], v} end)

    case parse_start(Map.get(ref, :start)) do
      nil -> Map.delete(ref, :start)
      start -> %{ref | start: start}
    end
  end

  defp parse_start(text) when is_binary(text) do
    case {DateTime.from_iso8601(text), Date.from_iso8601(text)} do
      {{:ok, start, _offset}, _not_a_date} -> start
      {_not_a_time, {:ok, date}} -> date
      _neither -> nil
    end
  end

  defp parse_start(_none), do: nil

  defp delete(user_id, event, args) do
    notify? = args["notify_attendees"] == true

    case EventDeletion.delete_event(user_id, event, scope(args), notify_attendees: notify?) do
      {:ok, deleted} ->
        deleted_outcome(deleted)

      {:error, %{reason: :unconfirmed} = failure} ->
        unconfirmed(Map.get(failure, :cause), event)

      {:error, %{reason: :another_copy}} ->
        locate_own(user_id, event, args)

      {:error, %{reason: reason, retry: retry}} ->
        classify(reason, retry, event)
    end
  end

  # Gone from the calendar, but the meeting it belonged to or the attendees it
  # was meant to tell were left behind, which the organiser has to hear.
  defp deleted_outcome(%{linked_meeting: :cancel_failed}), do: {:deleted, :cancel_failed}
  defp deleted_outcome(%{attendees_notified: :failed}), do: {:deleted, :attendees_not_notified}
  defp deleted_outcome(_deleted), do: :deleted

  defp classify(reason, :queued, _event), do: {:queued, reason}

  defp classify({:rate_limited, seconds}, _retry, _event),
    do: {:snooze, :rate_limited, snooze(seconds)}

  defp classify(:rate_limited, _retry, _event), do: {:snooze, :rate_limited, snooze(nil)}

  defp classify(:circuit_open, _retry, event),
    do: {:snooze, :circuit_open, breaker_recovery(event)}

  defp classify(reason, :not_queued, _event) do
    if transient?(reason), do: {:retry, reason}, else: {:failed, reason}
  end

  # A lookup that could not say whether the event is gone is retried or
  # snoozed by what stopped it, as a delete is, and is otherwise reported as
  # `:unconfirmed`, whatever the provider's reason (see the moduledoc).
  defp unconfirmed(cause, event) do
    case classify(cause, :not_queued, event) do
      {:retry, _cause} -> {:retry, :unconfirmed}
      {:snooze, _cause, seconds} -> {:snooze, :unconfirmed, seconds}
      {:failed, _cause} -> {:failed, :unconfirmed}
    end
  end

  # The breaker lets a probe through once its recovery time has passed.
  defp breaker_recovery(event) do
    case ProviderConfig.parse_known(Map.get(event, :provider)) do
      {:ok, provider} ->
        provider
        |> CalendarCircuitBreaker.get_config()
        |> Map.fetch!(:recovery_timeout)
        |> div(1000)
        |> max(1)

      _unknown ->
        @default_snooze
    end
  end

  # The wait a rate limit asks for, bounded: the event stays hidden from the
  # grid, though it is still on the calendar, for as long as its delete waits.
  defp snooze(seconds) when is_integer(seconds) and seconds > 0,
    do: RetryHelpers.clamp_retry_after(seconds, max: @max_snooze, default: @default_snooze)

  defp snooze(_other), do: @default_snooze

  defp transient?(reason) when reason in @transient, do: true
  defp transient?({:http_error, status}) when is_integer(status), do: status >= 500
  defp transient?(_reason), do: false

  defp event_from(args),
    do: Map.new(@address_fields, &{&1, Map.get(args, Atom.to_string(&1))})

  defp scope(%{"scope" => "series"}), do: :series
  defp scope(_args), do: :occurrence
end
