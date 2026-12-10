defmodule Tymeslot.Integrations.Calendar.Events do
  @moduledoc """
  Public API for calendar event operations.

  Handles listing, creating, updating, and deleting calendar events.
  Adds context validation and normalisation before invoking the
  configured behaviour module (defaults to `Calendar.Runtime.Operations`).
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Availability.Reach
  alias Tymeslot.Availability.Schedules
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalDAV.Client, as: CalDAVClient
  alias Tymeslot.Integrations.Calendar.CalDAV.QueueWiring
  alias Tymeslot.Integrations.Calendar.CalDAV.SeriesWrites
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.Exchange.ItemNotes, as: ExchangeItemNotes
  alias Tymeslot.Integrations.Calendar.Google.SeriesTransfer, as: GoogleSeriesTransfer
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Calendar.Outlook.SeriesTransfer, as: OutlookSeriesTransfer
  alias Tymeslot.Integrations.Calendar.Providers.ProviderAdapter
  alias Tymeslot.Integrations.Calendar.Shared.ProviderCommon
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Profiles.ProfileQueries

  require Logger

  # Failures a later replay cannot recover: queueing them would only keep a
  # dead row in the offline queue.
  # The organiser has no calendar Tymeslot can write to: none connected, or the
  # one a meeting names is gone. Nothing changes that but the organiser
  # connecting one, and a meeting booked before then never had an event.
  @no_calendar_errors [:no_calendar_client, :no_calendar_integration]

  # A repeat rule the provider has no pattern for, or one it would move onto
  # days the organiser never chose, is refused the same way every time, as is
  # a request the provider declined outright.
  @non_queueable_errors [
                          :unauthorized,
                          :not_found,
                          :meeting_not_found,
                          :rate_limited,
                          :refused,
                          :conference_refused,
                          :booking_calendar_unavailable,
                          :rule_not_supported_by_outlook,
                          :day_missing_in_some_months
                        ] ++
                          @no_calendar_errors

  # A meeting booked on the last bookable date can run for up to a day past
  # it, plus its after-buffer, so the fetch reaches that much further.
  defp meeting_reach_days, do: Reach.meeting_days()

  @type user_id :: pos_integer()
  @type integration_id :: pos_integer()
  @type create_context :: write_context()
  @type write_context ::
          user_id()
          | {integration_id(), user_id()}
          | MeetingSchema.t()
          | MeetingTypeSchema.t()
          | nil
  @type calendar_event_data :: %{
          required(:summary) => String.t(),
          required(:start_time) => DateTime.t(),
          required(:end_time) => DateTime.t(),
          optional(:location) => String.t(),
          optional(atom()) => term()
        }

  # ---------------------------
  # Queries
  # ---------------------------

  @doc """
  Fetch calendar events for the user's entire booking window.

  This ensures that all events within the advance booking period are available
  for conflict checking, not just the current month. The date is ignored: the
  window always runs from today.

  `opts` may carry the `:organizer_profile` the caller already holds, which
  saves reading it again.

  Returns `{:error, :profile_not_found}` when the organiser's profile cannot be
  loaded: an organiser without a profile has no booking page.
  """
  @spec get_calendar_events(Date.t() | any(), user_id(), keyword()) ::
          {:ok, list()} | {:error, term()}
  def get_calendar_events(_date, organizer_user_id, opts \\ []) do
    case organizer_profile(organizer_user_id, Keyword.get(opts, :organizer_profile)) do
      {:ok, profile} ->
        today = Clock.utc_today()

        end_date =
          Date.add(today, booking_window_days(profile, organizer_user_id) + meeting_reach_days())

        get_events_for_range_fresh(organizer_user_id, today, end_date)

      {:error, _reason} ->
        {:error, :profile_not_found}
    end
  end

  @doc """
  `get_calendar_events/3` with the organiser's profile taken from a request
  context, when it carries one.
  """
  @spec get_calendar_events_from_context(
          any(),
          user_id(),
          %{optional(:organizer_profile) => map() | nil} | nil
        ) ::
          {:ok, list()} | {:error, term()}
  def get_calendar_events_from_context(date, organizer_user_id, context) do
    get_calendar_events(date, organizer_user_id, organizer_profile: context[:organizer_profile])
  end

  @doc """
  Get fresh events for range with user context (preferred variant).

  A result saying the user's calendars could not all be read is not counted
  here: only the caller knows whether a guest was turned away by it, so the
  guest-facing reads record it for `HealthCheck.Alerting` themselves
  (`Tymeslot.Availability.Offer.HostCalendar`, `Tymeslot.Bookings.CalendarCheck`).
  """
  @spec get_events_for_range_fresh(user_id(), Date.t(), Date.t()) ::
          {:ok, list()} | {:error, term()}
  def get_events_for_range_fresh(user_id, start_date, end_date)
      when is_integer(user_id) do
    behaviour_module().get_events_for_range_fresh(user_id, start_date, end_date)
  end

  # ---------------------------
  # CRUD
  # ---------------------------

  @doc """
  Create an event using the user's booking calendar.

  Accepts a user_id, Meeting, or MeetingType to determine the target calendar.
  If a Meeting or MeetingType is provided, uses their configured calendar integration.
  Falls back to the user's primary calendar if not specified.

  `{:ok, created}` carries a `CreatedEvent` struct whatever the provider is:
  the UID the event was written under, plus whichever of the provider's own
  event id, ETag and calendar id that provider answered with. A caller reads
  the field it needs rather than matching on the provider.
  """
  @spec create_event(calendar_event_data(), create_context()) ::
          {:ok, CreatedEvent.t()} | {:error, term()}
  def create_event(event_data, context) do
    case context do
      id when is_integer(id) and id > 0 ->
        behaviour_module().create_event(event_data, id)

      {integration_id, user_id}
      when is_integer(integration_id) and integration_id > 0 and
             is_integer(user_id) and user_id > 0 ->
        behaviour_module().create_event(event_data, {integration_id, user_id})

      %MeetingSchema{} = meeting ->
        behaviour_module().create_event(event_data, meeting)

      %MeetingTypeSchema{} = meeting_type ->
        behaviour_module().create_event(event_data, meeting_type)

      nil ->
        behaviour_module().create_event(event_data, nil)

      _other ->
        {:error, :invalid_context}
    end
  end

  @doc """
  Update an event with optional target integration, meeting context, or user_id.

  On a CalDAV-family calendar, an `:occurrence` in `event_data` (see
  `Tymeslot.Integrations.Calendar.CalDAV.Events.occurrence/0`, with its
  `:changes`) edits only that occurrence of a series, with `scope: :all`
  every occurrence of it, and with `scope: :following` it and every later
  one, by splitting the series in two; success is then
  `{:ok, %{document: document}}` with the document the series now lives in,
  and for a split the resource made for the following occurrences under
  `:tail` (see `CalDAV.Events.split_series/4`). On Google and Outlook, an
  `:occurrence` of scope `:all` (see `Recurrence.SeriesMove.edit/0`, with the
  series' `:master_id`) edits every occurrence through the series' master,
  and success is `:ok`; with `scope: :following` and the occurrence's
  original start in `:slot`, it splits the series there, and success is
  `{:ok, %{tail: %{uid: uid, id: id}}}`, the series made for the following
  occurrences.
  """
  @spec update_event(
          String.t(),
          map(),
          pos_integer() | MeetingSchema.t() | {pos_integer(), pos_integer()} | nil
        ) ::
          :ok
          | {:ok, %{optional(:document) => String.t(), optional(:tail) => map()}}
          | {:error, term()}
  def update_event(uid, event_data, context) do
    behaviour_module().update_event(uid, event_data, context)
  end

  @doc """
  Fetches one event of a calendar integration straight from its provider,
  bypassing the sync cache. `event_ref` carries the event's `:uid`, and its
  `:provider_event_id` and `:calendar_id` where known.

  Answers `{:ok, events}` once a writable calendar of the account has it,
  `{:error, :not_found}` only when none does (a cancelled event counts as
  none), `{:error, :unsupported}` when the provider cannot fetch a single
  event, and `{:error, :no_calendar_integration}` for an integration that is
  not the user's or no longer active. See
  `Tymeslot.Integrations.Calendar.Runtime.EventOperations.fetch_event/2`.
  """
  @spec fetch_event(map(), {integration_id(), user_id()}) ::
          {:ok, list()} | {:error, :not_found} | {:error, term()}
  def fetch_event(event_ref, {integration_id, user_id} = context)
      when is_integer(integration_id) and is_integer(user_id) do
    behaviour_module().fetch_event(event_ref, context)
  end

  @doc """
  Delete an event with optional target integration, meeting context, or user_id.

  `opts` reach the provider unchanged; pass `provider_event_id:` when the
  event is addressed by its provider-native id rather than its iCal UID.
  Outlook and CalDAV count an event that is not there as deleted, unless
  `missing: :error` asks for `{:error, :not_found}`, as Google always answers.

  On a CalDAV-family calendar, `occurrence:` (see
  `Tymeslot.Integrations.Calendar.CalDAV.Events.occurrence/0`) deletes only
  that occurrence of a series; success is then `{:ok, %{document: document}}`
  with the document the rest of the series now lives in, `nil` once nothing
  of it was left and the resource was deleted.
  """
  @spec delete_event(String.t(), write_context(), keyword()) ::
          :ok | {:ok, %{document: String.t() | nil}} | {:error, term()}
  def delete_event(uid, context \\ nil, opts \\ []) do
    behaviour_module().delete_event(uid, context, opts)
  end

  @doc """
  Deletes an event on the provider, then reconciles any Tymeslot meeting
  linked to it as externally deleted.

  The linked meeting is looked up before the delete, so its attendee email
  can still be reported once the reconciliation has cancelled it. Nothing is
  reconciled when the delete fails.

  An event the account no longer has is not a failed delete (see
  `delete_confirmed/3`): its booking is reconciled exactly as a successful
  delete's would be, the result marked `already_gone: true`.

  Returns `{:ok, result}` where `result` carries `:uid`, `:integration_id`,
  `:reconcile_result` and, when a meeting was linked, `:meeting_attendee_email`.
  A delete of one occurrence (the `occurrence:` option of `delete_event/3`)
  also carries `:document`, the document the rest of the series now lives in.

  An `{:error, _}` return means the provider refused the delete and the event
  is still on the calendar. A reconciliation that fails once the event is
  gone is not that: it is reported in `:reconcile_result`, whether it came
  back as an error or blew up, so callers can tell the organiser their
  booking may still stand rather than that the delete failed.
  """
  @spec delete_event_and_reconcile(
          String.t(),
          String.t() | nil,
          {integration_id(), user_id()},
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  def delete_event_and_reconcile(
        uid,
        provider_event_id,
        {integration_id, _user_id} = context,
        opts
      ) do
    linked_meeting = live_linked_meeting(integration_id, provider_event_id, uid)

    with {:ok, deleted} <- delete_confirmed(uid, context, opts) do
      reconcile_result = reconcile_deleted(integration_id, provider_event_id, uid)

      result =
        Map.merge(deleted, %{
          uid: uid,
          integration_id: integration_id,
          reconcile_result: reconcile_result
        })

      case linked_meeting do
        {:ok, meeting} -> {:ok, Map.put(result, :meeting_attendee_email, meeting.attendee_email)}
        {:error, :not_found} -> {:ok, result}
      end
    end
  end

  # Only a meeting that still expects its calendar event is cancelled by the
  # delete; the copy of a cancelled, declined, expired or voided one is a
  # plain event.
  defp live_linked_meeting(integration_id, provider_event_id, uid) do
    with {:ok, meeting} <- Sync.find_meeting(integration_id, provider_event_id, uid) do
      if MeetingState.expects_calendar_event?(meeting),
        do: {:ok, meeting},
        else: {:error, :not_found}
    end
  end

  @doc """
  Deletes an event as `delete_event/3` does with `missing: :error`, and
  settles what the delete's `:not_found` means.

  That answer says only that nothing was at the address the delete used: the
  event may be gone, removed by another client or a sync race, or it may have
  been moved to another calendar since it was synced. So it is looked for in
  every writable calendar of the account (`fetch_event/2`, with `lookup:`
  merged into the ref: a series is found by its own UID, not its
  occurrence's). When none has it, it is off the calendar as asked, and the
  answer is `{:ok, %{already_gone: true}}`. When one does, the delete failed
  with `:not_found`; when the lookup fails, with `{:unconfirmed, reason}`. A
  provider that cannot fetch a single event has only the 404 to go on.

  Otherwise `{:ok, deleted}`, with the `:document` a delete of one occurrence
  answers, or the delete's own error.
  """
  @spec delete_confirmed(String.t(), {integration_id(), user_id()}, keyword()) ::
          {:ok, %{optional(:document) => String.t() | nil, optional(:already_gone) => true}}
          | {:error, term()}
  def delete_confirmed(uid, context, opts) do
    {lookup, opts} = Keyword.pop(opts, :lookup, %{})

    case delete_event(uid, context, Keyword.put(opts, :missing, :error)) do
      {:error, :not_found} -> confirm_gone(uid, context, opts, lookup)
      result -> deleted(result)
    end
  end

  # An event found anywhere is still on the calendar, so the delete's 404
  # stands as the failure it is. `:unsupported` leaves only the 404 to go on.
  defp confirm_gone(uid, context, opts, lookup) do
    event_ref = %{
      uid: uid,
      ical_uid: uid,
      provider_event_id: opts[:provider_event_id],
      calendar_id: opts[:calendar_id]
    }

    case fetch_event(Map.merge(event_ref, lookup), context) do
      {:ok, _found} -> {:error, :not_found}
      {:error, reason} when reason in [:not_found, :unsupported] -> {:ok, %{already_gone: true}}
      {:error, reason} -> {:error, {:unconfirmed, reason}}
    end
  end

  defp deleted(:ok), do: {:ok, %{}}
  defp deleted({:ok, %{document: document}}), do: {:ok, %{document: document}}
  defp deleted(error), do: error

  # The event is already off the calendar by the time this runs, so a raise
  # here must not escape as a failed delete: the caller would report an event
  # that no longer exists as still needing deleting, and say nothing about the
  # booking that was left standing. Reported as a failed reconciliation
  # instead, which is what it is.
  defp reconcile_deleted(integration_id, provider_event_id, uid) do
    Sync.reconcile(integration_id, provider_event_id, uid, :deleted)
  rescue
    error ->
      ErrorTracking.report_error(error, __STACKTRACE__, %{
        calendar_integration_id: integration_id,
        provider_event_id: provider_event_id
      })

      {:error, error}
  end

  @doc """
  Whether a calendar event is linked to a Tymeslot meeting, matched by
  provider event id first and iCal UID second.
  """
  @spec event_linked_to_booking?(integration_id(), String.t() | nil, String.t() | nil) ::
          boolean()
  def event_linked_to_booking?(integration_id, provider_event_id, uid) do
    match?({:ok, _meeting}, Sync.find_meeting(integration_id, provider_event_id, uid))
  end

  @doc """
  Moves a recurring series stored as one CalDAV resource into a collection
  of `user_id`'s CalDAV-family integration `destination.integration_id`,
  from their integration `source.integration_id`: the same integration or
  another, on the same server or another. See
  `CalDAV.SeriesWrites.move_series/5` for the order of the writes and what
  each failure leaves.

  `source` names the series' resource (`:href`) and carries the cached
  `:document` and `:etag` of it when the cache holds them; `destination`
  names the collection (`:calendar_path`), which must be one the
  destination integration writes to.

  Returns `{:ok, %{uid:, href:, calendar_path:, source: :removed |
  :left_behind}}` once the destination holds the series, or
  `{:error, reason}` with nothing written, including `:not_found` when the
  source integration is not the user's and `:no_destination_calendar` when
  the destination integration or collection is not one they can write to.
  """
  @spec move_caldav_series(
          user_id(),
          %{
            integration_id: integration_id(),
            href: String.t(),
            document: String.t() | nil,
            etag: String.t() | nil
          },
          %{integration_id: integration_id(), calendar_path: String.t()},
          keyword()
        ) :: {:ok, SeriesWrites.moved()} | {:error, term()}
  def move_caldav_series(user_id, source, destination, opts \\ []) do
    with {:ok, source_client} <- caldav_client(source.integration_id, user_id, :not_found),
         {:ok, destination_client} <-
           caldav_client(destination.integration_id, user_id, :no_destination_calendar) do
      SeriesWrites.move_series(
        source_client,
        destination_client,
        %{href: source.href, document: source.document, etag: source.etag},
        destination.calendar_path,
        opts
      )
    end
  end

  # The client each integration's own writes go out on: its server, its
  # credentials, and the collections it writes to. Looked up as the user's,
  # so an integration of anyone else resolves to nothing.
  defp caldav_client(integration_id, user_id, missing) do
    with {:ok, integration} <-
           Management.fetch_integration_for_user(integration_id, user_id),
         {:ok, %{client: %CalDAVClient{} = client}} <-
           ProviderAdapter.new_client_from_integration(integration) do
      {:ok,
       %{client | writable_calendar_paths: ProviderCommon.caldav_writable_paths(integration)}}
    else
      _none -> {:error, missing}
    end
  end

  @doc """
  Moves a Google recurring series, addressed by its master's id
  (`source.master_id`) on `source.calendar_id` of `user_id`'s Google
  integration `source.integration_id`, to `destination.calendar_id` of
  their Google integration `destination.integration_id`: the same
  integration, with Google's own move, or another, by a copy of the master
  and a delete of the original. See `Google.SeriesTransfer` for what each
  way carries and what each failure leaves.

  Returns `{:ok, %{uid:, id:, calendar_id:, source: :removed |
  :left_behind}}` once the destination holds the series, `uid` and `id`
  being the new master's `iCalUID` and id, or `{:error, reason}` with
  nothing written, including `:not_found` when the source integration is
  not the user's Google integration, `:no_destination_calendar` when the
  destination integration is not, and `:same_calendar` for a move to the
  calendar the series is on.
  """
  @spec move_google_series(
          user_id(),
          %{integration_id: integration_id(), calendar_id: String.t(), master_id: String.t()},
          %{integration_id: integration_id(), calendar_id: String.t()}
        ) :: {:ok, GoogleSeriesTransfer.moved()} | {:error, term()}
  def move_google_series(user_id, source, destination) do
    with {:ok, source, destination} <- series_ends("google", user_id, source, destination),
         do: GoogleSeriesTransfer.move(source, destination)
  end

  @doc """
  Moves an Outlook recurring series, addressed by its master's id
  (`source.master_id`), cached as on `source.calendar_id` of `user_id`'s
  Outlook integration `source.integration_id`, to `destination.calendar_id`
  of their Outlook integration `destination.integration_id`, the same one
  or another, by a copy of the master and a delete of the original. See
  `Outlook.SeriesTransfer` for what the copy carries and what each failure
  leaves.

  Returns `{:ok, %{uid:, id:, calendar_id:, source: :removed |
  :left_behind}}` once the destination holds the series, `uid` and `id`
  being the new master's `iCalUId` and id and `calendar_id` the id of the
  calendar that holds it, or `{:error, reason}` with nothing written,
  including `:not_found` when the source integration is not the user's
  Outlook integration, `:no_destination_calendar` when the destination
  integration is not, and `:same_calendar` for a move to the calendar the
  series is on.
  """
  @spec move_outlook_series(
          user_id(),
          %{integration_id: integration_id(), calendar_id: String.t(), master_id: String.t()},
          %{integration_id: integration_id(), calendar_id: String.t()}
        ) :: {:ok, OutlookSeriesTransfer.moved()} | {:error, term()}
  def move_outlook_series(user_id, source, destination) do
    with {:ok, source, destination} <- series_ends("outlook", user_id, source, destination),
         do: OutlookSeriesTransfer.move(source, destination)
  end

  @doc """
  Reads the notes of the item `item_id` in `user_id`'s Exchange mailbox
  `integration_id` from the server, which the sync does not cache; `nil` for
  an item without any. See `Exchange.ItemNotes`.
  """
  @spec fetch_exchange_notes(String.t(), {integration_id(), user_id()}) ::
          {:ok, String.t() | nil} | {:error, term()}
  def fetch_exchange_notes(item_id, {integration_id, user_id}) do
    with {:ok, integration} <-
           user_integration("exchange", integration_id, user_id, :not_found),
         do: ExchangeItemNotes.fetch(integration, item_id)
  end

  # Both ends of a series move with their integrations, each looked up as
  # the user's, so an integration of anyone else, or one of another
  # provider, resolves to nothing.
  defp series_ends(provider, user_id, source, destination) do
    with {:ok, source_integration} <-
           user_integration(provider, source.integration_id, user_id, :not_found),
         {:ok, destination_integration} <-
           user_integration(
             provider,
             destination.integration_id,
             user_id,
             :no_destination_calendar
           ) do
      {:ok,
       %{
         integration: source_integration,
         calendar_id: source.calendar_id,
         master_id: source.master_id
       }, %{integration: destination_integration, calendar_id: destination.calendar_id}}
    end
  end

  defp user_integration(provider, integration_id, user_id, missing) do
    case Management.fetch_integration_for_user(integration_id, user_id) do
      {:ok, %{provider: ^provider} = integration} -> {:ok, integration}
      _none -> {:error, missing}
    end
  end

  @doc """
  Queues a failed write on `target` for replay on the next sync cycle.

  `target` names the event (`:uid` and `:calendar_integration_id`) and
  `event_data` carries the fields needed to rebuild the write. Returns `:ok`
  when the write was queued, or `:ignored` when the integration has no
  offline queue (every provider outside the CalDAV family).

  Callers should consult `queueable_error?/1` first: a failure a retry cannot
  recover would only leave a dead row in the queue.
  """
  @spec queue_for_offline_retry(QueueWiring.meeting(), QueueWiring.action(), map()) ::
          :ok | :ignored
  def queue_for_offline_retry(target, action, event_data) do
    QueueWiring.tag(target, action, event_data)
  end

  @doc """
  Whether a failed calendar write is worth queueing for a later retry.

  Authorisation failures, missing events or meetings, and rate limiting are
  not: replaying the same write cannot succeed, or must wait on the
  provider's own retry schedule rather than the next sync cycle.
  """
  @spec queueable_error?(term()) :: boolean()
  def queueable_error?(reason) when reason in @non_queueable_errors, do: false
  def queueable_error?({:rate_limited, _seconds}), do: false
  def queueable_error?(_reason), do: true

  @doc """
  Whether a failed calendar write failed because the organiser has no calendar
  to write it to, rather than because a calendar refused it.

  Such a write has nothing to retry: a meeting booked while no calendar was
  connected simply has no calendar event.
  """
  @spec no_calendar_error?(term()) :: boolean()
  def no_calendar_error?(reason), do: reason in @no_calendar_errors

  @doc """
  Returns the booking calendar integration info for a user, meeting type or meeting (id and path) used for event creation.
  """
  @spec get_booking_integration_info(
          pos_integer()
          | Tymeslot.MeetingTypes.MeetingTypeSchema.t()
          | Tymeslot.Meetings.MeetingSchema.t()
        ) ::
          {:ok, %{integration_id: pos_integer(), calendar_path: String.t() | nil}}
          | {:error, term()}
  def get_booking_integration_info(context) do
    behaviour_module().get_booking_integration_info(context)
  end

  # --- Private helpers ---

  defp behaviour_module do
    mod =
      AppEnv.get_env(
        :tymeslot,
        :calendar_module,
        Tymeslot.Integrations.Calendar.Runtime.Operations
      )

    if Code.ensure_loaded?(mod) do
      mod
    else
      Logger.warning("Configured calendar_module is not loaded, falling back to Operations",
        calendar_module: LogFormat.reason(mod)
      )

      Tymeslot.Integrations.Calendar.Runtime.Operations
    end
  end

  defp organizer_profile(_user_id, %{} = profile), do: {:ok, profile}
  defp organizer_profile(user_id, nil), do: ProfileQueries.get_by_user_id(user_id)

  # The prefetch range must cover the furthest date any of the host's schedules
  # or meeting types can be booked into: a meeting type on a longer window than
  # the default would otherwise offer slots for dates this range never fetched
  # events for.
  defp booking_window_days(%{id: profile_id}, user_id) when is_integer(profile_id) do
    profile_id
    |> Schedules.list_for_profile()
    |> Enum.map(& &1.advance_booking_days)
    |> Enum.concat(List.wrap(MeetingTypes.max_advance_booking_days_override(user_id)))
    |> Enum.max(fn -> 90 end)
  end

  defp booking_window_days(_profile, _user_id), do: 90
end
