defmodule Tymeslot.Integrations.Calendar.Google.SyncCycle do
  @moduledoc """
  One sync cycle of a Google Calendar integration: what a sync reads from
  Google and writes to the cache, with no knowledge of the job running it.

  The booking calendar is read as a delta from the stored sync token, or
  bootstrapped in full when there is none or Google expired it. The
  selected secondary calendars are read in full each run, over the sync
  window, as is the booking calendar when a sync was requested and once a
  week (`Tymeslot.Integrations.Calendar.Google.FullListing`). The
  instances of every series the delta names are read in full too, since a
  delta need not cancel the old instances of a retimed series. Those
  listings carry no deletions, so once a run has read every calendar, the
  rows the listings no longer returned are swept
  (`Tymeslot.Integrations.Calendar.Google.CacheSweep`).

  Several of the calendars can hold a copy of one meeting, which the cache
  keeps as one row; `Tymeslot.Integrations.Calendar.Google.CalendarCopies`
  decides whose copy that is, and passes it on when one calendar loses it. A
  delta does not say that the booking calendar still holds an unchanged
  event, so when a sweep would delete another calendar's rows, or a calendar
  that still has rows is gone from Google, the booking calendar is listed in
  full first and takes those it holds. A calendar that is gone is de-selected
  only after that: until the booking calendar could be read, its rows go on
  blocking their time, and the next run finds it gone again.

  A listing does not tell that the event of a booking was deleted. One that a
  listing of the booking calendar leaves out is looked into
  (`Tymeslot.Integrations.Calendar.Google.UnlistedBookings`), and a run ends by
  asking for the events in other calendars by their id
  (`Tymeslot.Integrations.Calendar.Google.BookingsElsewhere`).

  A secondary calendar Google refuses is skipped, and its host told when that
  closes the booking page (`Tymeslot.Integrations.Calendar.ReadRefusal`).
  """

  require Logger

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Logging.LogLevel
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.Google.AnnouncedChanges
  alias Tymeslot.Integrations.Calendar.Google.BookingsElsewhere
  alias Tymeslot.Integrations.Calendar.Google.CacheSweep
  alias Tymeslot.Integrations.Calendar.Google.CalendarCopies
  alias Tymeslot.Integrations.Calendar.Google.CancelledBookings
  alias Tymeslot.Integrations.Calendar.Google.FullListing
  alias Tymeslot.Integrations.Calendar.Google.Provider, as: GoogleProvider
  alias Tymeslot.Integrations.Calendar.Google.ReadFailure
  alias Tymeslot.Integrations.Calendar.Google.SeriesMaster
  alias Tymeslot.Integrations.Calendar.Google.UnlistedBookings
  alias Tymeslot.Integrations.Calendar.PushSilence
  alias Tymeslot.Integrations.Calendar.ReadRefusal
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Integrations.Calendar.SeriesRules
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncBroadcast
  alias Tymeslot.Integrations.Shared.FailureLevel

  @doc """
  Runs one sync cycle of the Google integration `integration`.

  Reads the booking calendar's delta from its sync token, or bootstraps it
  when the token is missing or expired; then, with `list_booking_calendar:
  true` or when that is due, reads the booking calendar in full too, and
  reads each selected
  secondary calendar in full. Once every calendar has been read, the rows
  the listings no longer returned are swept.

  Returns `:ok`, or `{:error, reason}` where `reason` is one of the
  `t:ReadFailure.t/0` reasons the caller is expected to interpret, or any other
  term for a failure worth retrying.
  """
  @spec run(CalendarIntegrationSchema.t(), keyword()) :: :ok | {:error, ReadFailure.t() | term()}
  def run(%CalendarIntegrationSchema{} = integration, opts \\ []) do
    # The start is taken before anything is read from Google: every row this
    # run writes is written after it, which is what lets `CacheSweep`
    # and `CalendarCopies` tell the rows a listing returned from the ones it
    # no longer does.
    copies = CalendarCopies.new(integration, DateTime.utc_now(:microsecond))

    case Config.google_calendar_api_module().list_events_incremental(integration) do
      {:ok, %{events: events, next_sync_token: next_sync_token}} ->
        event_count = length(events)

        Logger.log(
          LogLevel.for_counts(event_count),
          "Incremental Google Calendar sync fetched events",
          calendar_integration_id: integration.id,
          event_count: event_count
        )

        PushSilence.observe(integration, AnnouncedChanges.modified_at(events))

        relist =
          cond do
            Keyword.get(opts, :list_booking_calendar, false) -> :calendar
            FullListing.due?(integration, copies.started_at) -> {:due, events}
            true -> {:series, events}
          end

        process_incremental_sync(copies, events, next_sync_token, relist)

      {:error, :gone, _message} ->
        Logger.warning(
          "Google Calendar sync token expired; performing full bootstrap resync",
          calendar_integration_id: integration.id
        )

        bootstrap_integration(copies)

      {:error, :no_sync_token} ->
        Logger.info(
          "Google Calendar integration has no sync token; performing initial bootstrap",
          calendar_integration_id: integration.id
        )

        bootstrap_integration(copies)

      failure ->
        ReadFailure.settle(integration, :delta, failure)
    end
  end

  # Unlike a delta, the bootstrap is a complete windowed listing of the
  # booking calendar, so it is swept like a secondary calendar's.
  defp bootstrap_integration(%CalendarCopies{integration: integration} = copies) do
    listed = listing(integration, Defaults.booking_calendar_id(integration), Sync.window())

    case Config.google_calendar_api_module().bootstrap_sync(integration) do
      {:ok, %{events: events, next_sync_token: next_sync_token}} ->
        Logger.info("Google Calendar bootstrap fetched events",
          calendar_integration_id: integration.id,
          event_count: length(events)
        )

        process_incremental_sync(copies, events, next_sync_token, listed)

      failure ->
        ReadFailure.settle(integration, :bootstrap, failure)
    end
  end

  # The sweep runs once every calendar has been read, and only when every
  # one was: a row a calendar's listing no longer returns may be one another
  # calendar of the integration now returns (an event moved between them,
  # its row still filed under the calendar it came from), and that listing
  # rewrites it, which spares it.
  #
  # The rows of cancelled events go once the other calendars have had the
  # chance to take them, whether or not those could be read, and the sync
  # token is stored only then: a run cut short before reads the same
  # cancellations again. A booking whose event could not be looked for holds
  # nothing back (`CancelledBookings`).
  #
  # `listed` is what the booking calendar's own read covered: the bootstrap's
  # complete listing, or for a delta what is read of it besides
  # (`relist_booking_calendar/2`).
  defp process_incremental_sync(%{integration: integration} = copies, events, token, listed) do
    case process_booking_calendar(copies, events, listed) do
      {:ok, copies} ->
        copies |> read_listings(listed) |> finish(copies, token)

      {:error, reason} = error ->
        Logger.error("Google Calendar event processing failed; sync token NOT updated",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(reason)
        )

        error
    end
  end

  defp process_booking_calendar(%{integration: integration} = copies, events, listed) do
    {cancelled, active} = split_cancelled(events)
    refs = Enum.map(cancelled, &cancelled_ref/1)
    copies = CalendarCopies.release(copies, refs)
    booking_id = Defaults.booking_calendar_id(integration)

    # What Google still has is cached first: the lookups of cancelled bookings
    # can take minutes. A listing (the bootstrap's) changed nothing; a delta did.
    with :ok <- cache_events(copies, active, booking_id, not is_list(listed)),
         :ok <- CancelledBookings.reconcile(integration, refs) do
      {:ok, if(is_list(listed), do: booking_calendar_listed(copies), else: copies)}
    end
  end

  defp read_listings(copies, listed) do
    with {:ok, copies, booking_listed} <- relist_booking_calendar(copies, listed),
         {:ok, copies, secondary_listed, missing_ids} <- sync_secondary_calendars(copies) do
      hand_over(copies, booking_listed, secondary_listed, missing_ids)
    end
  end

  # Has the booking calendar take the rows it holds of calendars that lost
  # them or are gone, then answers the listings to sweep.
  defp hand_over(%{integration: integration} = copies, booking_listed, secondary_listed, missing) do
    window = Sync.window()
    gone = Enum.flat_map(missing, &listing(integration, &1, window))

    case claim_for_booking_calendar(copies, gone ++ secondary_listed) do
      {:ok, claimed} ->
        with :ok <- deselect_missing_calendars(integration, missing),
             do: {:ok, booking_listed ++ claimed ++ secondary_listed}

      # Nothing is swept or de-selected: the rows stay for the next run.
      :unread ->
        {:ok, []}
    end
  end

  # Deleted while this cycle read it: there is nothing left to write to.
  defp finish({:error, :integration_gone} = gone, _copies, _token), do: gone

  defp finish(read, copies, token) do
    CalendarCopies.drop_released(copies)
    :ok = persist_sync_state(copies.integration, token)

    result =
      with {:ok, listed} <- read do
        CacheSweep.sweep(copies.integration, listed, copies.started_at)
        SyncBroadcast.broadcast_sync_complete(copies.integration.user_id, copies.integration.id)
        :ok
      end

    # Last, since it may ask for twenty events one after the other.
    BookingsElsewhere.check(copies.integration, copies.started_at)
    result
  end

  # Rows of another calendar that a sweep is about to delete, or whose
  # calendar is gone, may be meetings the booking calendar holds too, which
  # its delta does not mention. It is read in full for them, so that it takes
  # those it holds.
  defp claim_for_booking_calendar(%{integration: integration} = copies, others) do
    booking_id = Defaults.booking_calendar_id(integration)

    if CalendarCopies.listed?(copies, booking_id) or
         not CacheSweep.any_gone?(integration, others, copies.started_at) do
      {:ok, []}
    else
      case relist_booking_calendar(copies, :calendar) do
        {:ok, _copies, [_first | _rest] = listed} -> {:ok, listed}
        _refused_or_failed -> :unread
      end
    end
  end

  defp booking_calendar_listed(%{integration: integration} = copies) do
    FullListing.record(integration, copies.started_at)
    UnlistedBookings.check(integration, copies.started_at)
    CalendarCopies.listed(copies, Defaults.booking_calendar_id(integration))
  end

  defp relist_booking_calendar(copies, listed) when is_list(listed), do: {:ok, copies, listed}

  # Nobody waits for the weekly listing, so one that fails neither fails the
  # sync nor leaves the series the delta names unread. It stays due.
  defp relist_booking_calendar(copies, {:due, events}) do
    case relist_booking_calendar(copies, :calendar) do
      {:ok, _copies, [_first | _rest]} = listed ->
        listed

      _refused_or_failed ->
        Logger.warning("Google booking calendar not listed in full; trying again next sync",
          calendar_integration_id: copies.integration.id
        )

        relist_booking_calendar(copies, {:series, events})
    end
  end

  # A requested sync reads the booking calendar in full, as a secondary
  # calendar is read on every run.
  defp relist_booking_calendar(%{integration: integration} = copies, :calendar) do
    {start_time, end_time} = window = Sync.window()
    calendar_id = Defaults.booking_calendar_id(integration)

    case sync_listed_calendar(copies, calendar_id, start_time, end_time) do
      :listed ->
        {:ok, booking_calendar_listed(copies), listing(integration, calendar_id, window)}

      {:halt, value} ->
        value

      # Refused or missing: nothing is swept, and the delta has done its work.
      _skipped ->
        {:ok, copies, []}
    end
  end

  # Each series the delta names is listed whole, and swept of its own rows
  # alone. A series whose listing fails is not swept this run.
  defp relist_booking_calendar(%{integration: integration} = copies, {:series, events}) do
    {start_time, end_time} = window = Sync.window()
    calendar_id = Defaults.booking_calendar_id(integration)

    listed =
      events
      |> Enum.map(& &1["recurringEventId"])
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
      |> Enum.filter(&relist_series(copies, calendar_id, &1, start_time, end_time))
      |> Enum.flat_map(fn master_id ->
        for label <- CalendarCopies.labels(integration, calendar_id),
            do: {label, window, master_id}
      end)

    {:ok, copies, listed}
  end

  # A complete listing of `calendar_id`, for the sweep, under each id its rows
  # may be filed under.
  defp listing(integration, calendar_id, window),
    do: for(label <- CalendarCopies.labels(integration, calendar_id), do: {label, window})

  defp relist_series(copies, calendar_id, master_id, start_time, end_time) do
    integration = copies.integration

    with {:ok, instances} <-
           Config.google_calendar_api_module().list_instances(
             integration,
             calendar_id,
             master_id,
             start_time,
             end_time
           ),
         :ok <- cache_events(copies, instances, calendar_id) do
      true
    else
      failure ->
        Logger.warning("Could not list a changed Google series' instances; not sweeping it",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(failure)
        )

        false
    end
  end

  # Iterates each selected secondary calendar, accumulating the ids of any that
  # no longer exist on Google's side, for `hand_over/4` to de-select in a
  # single write so that they are not fetched (and answered 404) on every sync,
  # and the calendars read in full, for the sweep. A run that fails on one of
  # them de-selects none. They are read in order of precedence
  # (`CalendarCopies`), so that a row a higher calendar has lost is known to be
  # free when a lower one is read. The accumulator is
  # `{status, copies, missing_ids, listed}`.
  defp sync_secondary_calendars(%{integration: integration} = copies) do
    {start_time, end_time} = window = Sync.window()
    calendar_ids = CalendarCopies.secondary_calendar_ids(integration)

    {status, copies, missing_ids, listed} =
      Enum.reduce_while(calendar_ids, {:ok, copies, [], []}, fn calendar_id,
                                                                {:ok, copies, missing, listed} ->
        case sync_listed_calendar(copies, calendar_id, start_time, end_time) do
          :listed ->
            copies = CalendarCopies.listed(copies, calendar_id)
            read = listing(integration, calendar_id, window)
            {:cont, {:ok, copies, missing, read ++ listed}}

          :skipped ->
            {:cont, {:ok, CalendarCopies.refused(copies, calendar_id), missing, listed}}

          # A calendar that is gone holds nothing.
          :not_found ->
            copies = CalendarCopies.listed(copies, calendar_id)
            {:cont, {:ok, copies, [calendar_id | missing], listed}}

          {:halt, value} ->
            {:halt, {value, copies, missing, listed}}
        end
      end)

    # A run that never gets here learnt nothing of these calendars.
    ReadRefusal.settle(integration, CalendarCopies.reads(copies, calendar_ids))

    if status == :ok, do: {:ok, copies, listed, missing_ids}, else: status
  end

  defp sync_listed_calendar(
         %{integration: integration} = copies,
         calendar_id,
         start_time,
         end_time
       ) do
    case Config.google_calendar_api_module().list_events(
           integration,
           calendar_id,
           start_time,
           end_time
         ) do
      {:ok, events} ->
        case cache_events(copies, events, calendar_id) do
          :ok -> :listed
          error -> {:halt, error}
        end

      {:error, :not_found, _message} ->
        Logger.warning("Google Calendar secondary calendar not found; de-selecting",
          calendar_integration_id: integration.id,
          calendar_id: calendar_id
        )

        :not_found

      {:error, :circuit_open} ->
        Logger.warning("Google Calendar circuit breaker open during secondary sync",
          calendar_integration_id: integration.id
        )

        {:halt, {:error, :circuit_open}}

      # `:refused` is a 4xx whose wording does not say that access is missing.
      # Asked again, it would be refused again.
      {:error, type, message} when type in [:unauthorized, :refused] ->
        Logger.warning("Google Calendar secondary sync refused; skipping calendar",
          calendar_integration_id: integration.id,
          calendar_id: calendar_id,
          error: LogFormat.reason(message)
        )

        :skipped

      {:error, :oauth_client_rejected, _message} ->
        Logger.warning("Google refused the OAuth app during secondary sync",
          calendar_integration_id: integration.id
        )

        {:halt, {:error, :oauth_client_rejected}}

      {:error, type, reason} ->
        Logger.log(FailureLevel.of(type), "Google Calendar secondary sync failed",
          calendar_integration_id: integration.id,
          calendar_id: calendar_id,
          error: LogFormat.reason(reason)
        )

        {:halt, {:error, reason}}

      {:error, reason} ->
        Logger.log(FailureLevel.of(reason), "Google Calendar secondary sync failed",
          calendar_integration_id: integration.id,
          calendar_id: calendar_id,
          error: LogFormat.reason(reason)
        )

        {:halt, {:error, reason}}
    end
  end

  defp deselect_missing_calendars(_integration, []), do: :ok

  defp deselect_missing_calendars(integration, missing_ids) do
    case Selection.deselect_missing(integration, missing_ids) do
      {:ok, _updated} ->
        :ok

      # Deleted while this cycle read it: the job is discarded, as any cycle
      # whose integration went is.
      {:error, :not_found} ->
        {:error, :integration_gone}

      {:error, reason} ->
        Logger.error("Failed to de-select missing Google calendars",
          calendar_integration_id: integration.id,
          calendar_ids: missing_ids,
          error: LogFormat.reason(reason)
        )

        :ok
    end
  end

  # Caches what a read of `calendar_id` returned, as far as that calendar
  # stands for the rows (`CalendarCopies.write/3`), and reconciles the
  # meetings linked to the events written. A cancelled event is passed over:
  # only the booking calendar's delta reports cancellations
  # (`process_booking_calendar/3`), and a listing's sweep finds what is gone.
  # `changed?` says the events are changes rather than a listing, so their
  # series' rules are read again however fresh (`SeriesRules.refresh/4`).
  defp cache_events(
         %{integration: integration} = copies,
         raw_events,
         calendar_id,
         changed? \\ false
       ) do
    {_cancelled, active} = split_cancelled(raw_events)
    context = normalisation_context(copies, calendar_id)

    with {:ok, calendar_events} <- GoogleProvider.normalise_events(active, context),
         :ok =
           SeriesRules.refresh(integration.id, calendar_events, SeriesMaster.reader(integration),
             changed: changed?
           ),
         {:ok, written} <- CalendarCopies.write(copies, calendar_id, calendar_events) do
      Sync.post_commit_reconciliation(integration, written)
    end
  rescue
    e ->
      {:error, Exception.message(e)}
  end

  defp split_cancelled(raw_events),
    do: Enum.split_with(raw_events, &(&1["status"] == "cancelled"))

  # Stamped with the start of the run, before Google was asked anything: what
  # Tymeslot has written to an event since may not be in the read
  # (`SyncReconciliation`).
  defp normalisation_context(copies, calendar_id) do
    %{
      calendar_integration_id: copies.integration.id,
      provider_calendar_id: calendar_id,
      synced_at: copies.started_at
    }
  end

  # An instance is cached under a uid built from its original start, which a
  # cancellation may not carry; its own id addresses the row exactly.
  defp cancelled_ref(%{"recurringEventId" => series_id} = event) when is_binary(series_id),
    do: %{provider_event_id: event["id"], uid: nil}

  defp cancelled_ref(event), do: %{provider_event_id: event["id"], uid: event["iCalUID"]}

  defp persist_sync_state(integration, next_sync_token) do
    if next_sync_token,
      do: CalendarIntegrationQueries.put_google_sync_token(integration, next_sync_token)

    attrs = %{last_external_sync_at: DateTime.utc_now(:second)}

    case CalendarIntegrationQueries.update_sync_state(integration, attrs) do
      {:ok, _updated} ->
        :ok

      {:error, changeset} ->
        Logger.warning("Failed to persist Google Calendar sync state",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(changeset)
        )

        :ok
    end
  end
end
