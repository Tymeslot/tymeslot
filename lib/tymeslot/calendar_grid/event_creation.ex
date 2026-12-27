defmodule Tymeslot.CalendarGrid.EventCreation do
  @moduledoc """
  Domain orchestration for creating calendar-grid events.

  Takes plain payload maps (never a LiveView socket) and is invoked from a
  supervised Task. Responsibilities:

    * build iCal event data from the dashboard create form,
    * plan and attach video-conference data (inline Google Meet, a Teams
      meeting attached to the Outlook event once it is written, or a
      separately-provisioned room),
    * call the calendar provider via `Calendar.Events`, queueing a failed
      create for offline retry,
    * drop the organiser's cached availability so the newly blocked time
      stops being offered on the booking page,
    * fire attendee notifications, and
    * look up integration metadata for the cache row.

  Side effects that need to reach the user (e.g. a "reconnect your calendar"
  flash) are surfaced as data in the returned `{:ok, result}` map — never via
  `send/2` back into the LiveView — because this code runs in a Task process
  whose mailbox the LiveView never reads. The web layer maps those flags to
  flashes.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  require Logger

  alias Tymeslot.Availability
  alias Tymeslot.Bookings.CreateAdHoc
  alias Tymeslot.CalendarGrid.EventVideo
  alias Tymeslot.CalendarGrid.EventVideoRooms
  alias Tymeslot.CalendarGrid.ProviderPayload
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.Calendar.ICalBuilder
  alias Tymeslot.Integrations.Calendar.Outlook.EventMapper
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.SystemPause
  alias Tymeslot.Integrations.MeetingProvisioning
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Integrations.Video.EventDetails
  alias Tymeslot.Integrations.Video.Rooms, as: VideoRooms
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.Guests

  @doc """
  Creates a calendar event from a resolved create-form payload.

  The payload carries the `:creating` form map, the organiser `:user_id`, the
  parsed `:start_at`/`:end_at` datetimes and, optionally, the organiser's
  `:timezone`, the zone a repeating event is written in
  (`ProviderPayload.put_series_zone/2`). On success the returned map
  carries everything the web layer needs to cache the event, notify the grid,
  and flash the user (including `:reauth_required` when the integration's
  credentials need re-encrypting).

  A failed create is queued for replay on the next sync when the error is one
  a retry can recover (see `Calendar.Events.queueable_error?/1`) and the
  integration has an offline queue (the CalDAV family), and the failure reports
  `retry: :queued`; otherwise `retry: :not_queued`. The guests of a queued
  create are invited once it has reached the calendar.

  A repeat rule Outlook cannot write as asked is refused first
  (`:rule_not_supported_by_outlook` or `:day_missing_in_some_months`, see
  `Outlook.RecurrenceConverter`), before a video room is made for an event
  that is never written. The check maps the event's timing exactly as the
  write does, so it reads the series' start date and `UNTIL` in the
  organiser's zone.
  """
  @spec run_create_event(map()) ::
          {:ok, map()} | {:error, %{reason: term(), retry: :queued | :not_queued}}
  def run_create_event(payload) do
    case refused_rule(payload) do
      nil -> write_event(payload)
      reason -> {:error, %{reason: reason, retry: :not_queued}}
    end
  end

  defp write_event(payload) do
    %{creating: creating, user_id: user_id, start_at: start_at, end_at: end_at} = payload

    # Generate the UID upfront so both the provider write AND the offline
    # queue tag (on failure) reference the same identifier. CalDAV PUTs
    # with a caller-supplied UID are addressed by that UID server-side,
    # so a retry targets the same event.
    uid = ICalBuilder.generate_uid()

    # Canonical event-details shape used by the video provider and the
    # provisioning strategy. Times are merged from the resolved start_at/end_at
    # since they are only available after parsing the form dates.
    event_details =
      EventDetails.from_creating_form(
        Map.merge(creating, %{start_time: start_at, end_time: end_at})
      )

    # Decide how to attach a Google Meet link (if any). The "inline" strategy
    # piggybacks a `conferenceData.createRequest` onto the calendar create
    # itself (avoiding a duplicate event) when both the calendar and video
    # integrations point at the same Google account. The "separate" strategy
    # falls back to provisioning a Meet via the video provider, which writes
    # its own event to Google Calendar and surfaces the URL up-front. The
    # "attach" strategy is Teams on the Outlook calendar's own Microsoft
    # account: the meeting is switched on for the event once it is written.
    plan =
      MeetingProvisioning.plan(creating.integration_id, creating[:video_integration_id], user_id)

    warn_unusable_video(plan, creating[:video_integration_id], user_id)

    # What recording a room made for this event needs: the event's identity in
    # the calendar and its timing (see `EventVideoRooms.record/2`).
    grid_event = %{
      user_id: user_id,
      calendar_integration_id: creating.integration_id,
      uid: uid,
      all_day: Map.get(creating, :all_day, false),
      start: start_at,
      end: end_at,
      recurrence_rule: Map.get(creating, :recurrence_rule),
      timezone: payload[:timezone]
    }

    video_context = provision_video_room_for_plan(plan, event_details, grid_event)

    event_data =
      build_event_data(uid, payload, event_details, video_context, plan)

    result =
      CalendarEvents.create_event(
        event_data,
        {creating.integration_id, user_id}
      )

    finalise_create_result(result, %{
      uid: uid,
      creating: creating,
      user_id: user_id,
      start_at: start_at,
      end_at: end_at,
      plan: plan,
      video_context: video_context,
      event_details: event_details,
      grid_event: grid_event,
      event_data: event_data
    })
  end

  @doc """
  Creates an ad-hoc meeting from a flat params map (used by the calendar grid's
  ad-hoc creation flow).

  With `managed_by_host: true` the meeting has no main participant: the host
  manages it alone (`Tymeslot.Meetings.HostManaged`) and every address in
  `guest_emails` is a guest. The first of them fills the attendee fields a
  calendar entry needs, under their address for a name, as the first
  participant does on a meeting confirmed from a poll
  (`Tymeslot.Polls.Confirm`); they stay a guest like the rest, so no
  attendee fields are taken from `params`.
  """
  @spec run_create_ad_hoc_meeting(map()) :: {:ok, map()} | {:error, term()}
  def run_create_ad_hoc_meeting(params) do
    {attendee, guest_emails} = attendee_and_guests(params)

    ad_hoc_params = %{
      title: params.title,
      start_time: params.start_time,
      end_time: params.end_time,
      attendee_name: attendee.name,
      attendee_email: attendee.email,
      attendee_timezone: params[:attendee_timezone] || "Etc/UTC",
      organizer_user_id: params.organizer_user_id,
      calendar_integration_id: params[:calendar_integration_id],
      calendar_path: params[:calendar_id],
      video_integration_id: params[:video_integration_id],
      organizer_note: params[:organizer_note],
      attendee_locale: params[:attendee_locale],
      guest_emails: Guests.with_names(guest_emails, params[:guest_names] || %{}),
      reminders: params[:reminders] || [],
      managed_by_host: params[:managed_by_host] == true,
      location: params[:location]
    }

    case CreateAdHoc.execute(ad_hoc_params) do
      {:ok, meeting} ->
        {:ok, %{meeting_id: meeting.id, start_at: params.start_time, end_at: params.end_time}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Private

  # `CreateAdHoc` expects a pre-validated list. The form checks each address
  # as it is added, but the main guest can still be typed in afterwards as one
  # of them, so the list is settled here against the final address. Without a
  # main participant nothing is taken out: the attendee is the first guest,
  # and stays one. No guest at all leaves the attendee blank, which
  # `CreateAdHoc` refuses.
  defp attendee_and_guests(%{managed_by_host: true} = params) do
    case Guests.sanitize_emails(params[:guest_emails] || [], nil, Guests.max_guests()) do
      [first | _rest] = guests -> {%{name: first, email: first}, guests}
      [] -> {%{name: nil, email: nil}, []}
    end
  end

  defp attendee_and_guests(params) do
    {%{name: params.attendee_name, email: params.attendee_email},
     Guests.sanitize_emails(
       params[:guest_emails] || [],
       params.attendee_email,
       Guests.max_guests()
     )}
  end

  # The place the organiser gave the event, written as the provider's own
  # location field. None leaves the key out, so a provider never
  # receives an empty one.
  defp put_location(event_data, location) when is_binary(location) and location != "",
    do: Map.put(event_data, :location, location)

  defp put_location(event_data, _none), do: event_data

  # Outlook's repeat pattern is built from the event's timing, so the check
  # runs the Outlook mapping on that same timing (`timing_data/1`), read in the
  # same zone, rather than a reading of its own that could drift from it.
  defp refused_rule(%{creating: %{recurrence_rule: rule} = creating} = payload)
       when is_binary(rule) and rule != "" do
    with {:ok, %{provider: "outlook"}} <- CalendarIntegrationQueries.get(creating.integration_id),
         {:error, reason} <- EventMapper.format_event_data(timing_data(payload)) do
      reason
    else
      _writable -> nil
    end
  end

  defp refused_rule(_payload), do: nil

  # The event's timing and repeat rule as every provider write receives them.
  # For all-day events `start_at`/`end_at` are `Date` structs and `all_day`
  # is true: the provider mappers emit date-only values (Google `start.date`,
  # Outlook `isAllDay`, CalDAV `DTSTART;VALUE=DATE`) from a `Date` start/end.
  defp timing_data(%{creating: creating, start_at: start_at, end_at: end_at} = payload) do
    ProviderPayload.put_series_zone(
      %{
        start_time: start_at,
        end_time: end_at,
        all_day: Map.get(creating, :all_day, false),
        recurrence_rule: Map.get(creating, :recurrence_rule)
      },
      payload[:timezone]
    )
  end

  defp build_event_data(uid, payload, event_details, video_context, plan) do
    creating = payload.creating
    description = build_description(creating[:description], video_context)

    raw_base =
      payload
      |> timing_data()
      |> Map.merge(%{
        uid: uid,
        summary: creating.title,
        reminders: Map.get(creating, :reminders, []),
        calendar_integration_id: creating.integration_id,
        calendar_id: creating[:calendar_id],
        description: description
      })
      |> Map.merge(optional_fields(creating))

    base_data =
      raw_base
      |> put_location(creating[:location])
      |> MeetingProvisioning.attach_conference_data(plan)

    case event_details.attendees do
      [] -> base_data
      attendees -> Map.put(base_data, :attendees, attendees)
    end
  end

  # The place and free/busy are written only when the create gave them, so a
  # create without them sends what it always has and each provider keeps its
  # own default (busy). `transparency` is "opaque" or "transparent", which
  # every provider mapper reads.
  defp optional_fields(creating) do
    creating
    |> Map.take([:location, :transparency])
    |> Map.reject(fn {_field, value} -> value in [nil, ""] end)
  end

  defp finalise_create_result({:ok, %CreatedEvent{} = created}, ctx) do
    # Google and Outlook address the event by the id they returned, not by the
    # uid it was written under, so a room recorded under that uid learns it,
    # and Google only within the calendar it was written to. The provider's
    # own answer names that calendar where it reports one; the form's choice
    # is the fallback for the providers that do not.
    if ctx.video_context[:room_id],
      do:
        :ok =
          EventVideoRooms.identified(
            ctx.creating.integration_id,
            ctx.uid,
            CreatedEvent.local_uid(created),
            created.calendar_id || written_calendar_id(ctx.creating),
            CreatedEvent.cache_uid(created)
          )

    ctx = attach_video_room(ctx, created)

    case MeetingProvisioning.finalise(ctx.video_context, created, ctx.plan) do
      {:ok, video_context} ->
        build_create_success(
          created,
          ctx.creating,
          ctx.user_id,
          ctx.start_at,
          ctx.end_at,
          video_context
        )

      {:error, :no_meet_url, video_context} ->
        warning =
          dgettext(
            "dashboard_calendar_events",
            "Google Calendar saved the event but didn't return a Meet link — please try again or add it manually."
          )

        {:ok, result} =
          build_create_success(
            created,
            ctx.creating,
            ctx.user_id,
            ctx.start_at,
            ctx.end_at,
            video_context
          )

        {:ok, Map.put(result, :warning, warning)}
    end
  end

  defp finalise_create_result({:error, reason}, ctx) do
    {:error, %{reason: reason, retry: queue_retry(ctx, reason)}}
  end

  # The queued row carries the pre-generated UID and everything the failed
  # create was sending, so the replay writes the same event to the same
  # calendar.
  #
  # Deliberately no availability invalidation: a queued create exists on no
  # server yet, and availability is fetched from the providers rather than
  # read out of this table, so the slot is genuinely still free and dropping
  # the organiser's entries would only make the next booking page slower. The
  # sync that flushes the queue invalidates when the create actually lands.
  defp queue_retry(ctx, reason) do
    target = %{uid: ctx.uid, calendar_integration_id: ctx.creating.integration_id}

    with true <- CalendarEvents.queueable_error?(reason),
         :ok <- CalendarEvents.queue_for_offline_retry(target, :create, ctx.event_data) do
      keep_video(target, ctx.video_context)
      invite_after_sync(target, ctx)
      :queued
    else
      _not_queued -> :not_queued
    end
  end

  # The queue stores what the calendar is sent, which names the video only in
  # the description.
  defp keep_video(target, %{meeting_url: link, video_integration_id: video_id})
       when is_binary(link) do
    {:ok, _row} =
      ProviderCalendarEventQueries.apply_local_edit(
        target.calendar_integration_id,
        target.uid,
        %{video_link: link, video_integration_id: video_id}
      )

    :ok
  end

  defp keep_video(_target, _no_room), do: :ok

  defp invite_after_sync(target, ctx) do
    attendees = Map.get(ctx.event_data, :attendees, [])

    case AttendeeNotifications.event_queued(target, attendees, ctx.user_id) do
      {:ok, _held_or_nobody} ->
        :ok

      {:error, reason} ->
        Logger.error("Could not hold the invitations of a queued calendar event",
          calendar_integration_id: target.calendar_integration_id,
          reason: LogFormat.reason(reason)
        )
    end
  end

  # An all-day create carries its dates in `start_at`/`end_at` (see
  # `build_event_data/5`); the invitation reads an all-day event by the same
  # fields a cached one has, so they are renamed to match.
  defp notify_timing(%{all_day: true}, %Date{} = start_date, %Date{} = end_date),
    do: %{all_day: true, start_date: start_date, end_date: end_date}

  defp notify_timing(_creating, start_at, end_at), do: %{start_at: start_at, end_at: end_at}

  # A video integration was asked for but is not one the user can use
  # (another user's, switched off, disconnected): the event is written without
  # a room, and the refusal is logged.
  defp warn_unusable_video(:none, video_id, user_id) when is_integer(video_id) do
    Logger.warning("Video integration not usable; event created without a video room",
      user_id: user_id,
      video_integration_id: video_id
    )
  end

  defp warn_unusable_video(_plan, _video_id, _user_id), do: :ok

  defp provision_video_room_for_plan(:none, _event_details, _grid_event), do: %{}

  defp provision_video_room_for_plan({:inline, _video_id}, _event_details, _grid_event),
    do: %{}

  # Made in `attach_video_room/2`, once the calendar has named the event.
  defp provision_video_room_for_plan({:attach, _video_id}, _event_details, _grid_event),
    do: %{}

  defp provision_video_room_for_plan({:separate, video_id}, event_details, grid_event) do
    provision_video_room(video_id, event_details, grid_event)
  end

  # Teams on the Outlook calendar's own Microsoft account: the meeting is
  # switched on for the event just written, addressed by the id Outlook gave
  # it, so the organiser's calendar holds the event once rather than beside a
  # second one carrying the meeting. The link lives on the event's own online
  # meeting, as a Meet link Google makes lives on its conference, so the
  # description written to the calendar carries no line for it.
  defp attach_video_room(
         %{plan: {:attach, video_id}} = ctx,
         %CreatedEvent{provider_event_id: event_id} = created
       )
       when is_binary(event_id) and event_id != "" do
    video_context =
      provision_video_room(
        video_id,
        ctx.event_details,
        Map.put(ctx.grid_event, :provider_event_id, event_id),
        MeetingProvisioning.attach_opts(
          ctx.creating.integration_id,
          ctx.grid_event.user_id,
          event_id,
          created.calendar_id || written_calendar_id(ctx.creating)
        )
      )

    %{ctx | video_context: video_context}
  end

  # Outlook answered without naming the event: nothing to attach the meeting
  # to, and a meeting on an event of its own now could not be written into the
  # description already sent. The event keeps its integration with no link,
  # from which choosing Teams again provisions one.
  defp attach_video_room(%{plan: {:attach, video_id}} = ctx, _created) do
    Logger.warning("Outlook did not name the event it created; no Teams meeting attached",
      user_id: ctx.user_id,
      video_integration_id: video_id
    )

    ctx
  end

  defp attach_video_room(ctx, _created), do: ctx

  defp build_create_success(
         %CreatedEvent{} = created,
         creating,
         user_id,
         start_at,
         end_at,
         video_context
       ) do
    # The key the provider's sync caches the event under: Google and Outlook
    # report an iCalendar UID of their own, and a row cached under their event
    # id instead would be joined by a second one on the next sync.
    uid = CreatedEvent.cache_uid(created)

    {provider, default_booking_calendar_id, reauth_required?} =
      lookup_integration_metadata(creating.integration_id)

    meeting_url = video_context[:meeting_url]
    video_room_id = video_context[:room_id]

    notify_event =
      creating
      |> notify_timing(start_at, end_at)
      |> Map.merge(%{
        uid: uid,
        summary: creating.title,
        location: creating[:location],
        description: build_description(creating[:description], video_context),
        video_link: meeting_url,
        attendee_video_url: meeting_url,
        recurrence_rule: creating[:recurrence_rule],
        ical_sequence: 0,
        calendar_integration: %{user_id: user_id}
      })

    attendees =
      Enum.map(creating[:attendees] || [], fn email -> %{email: email} end)

    # The provider write has landed, so the organiser is now busy for this
    # slot. Availability is memoised per user, so without this the booking
    # page keeps offering the hour the host has just blocked until the entries
    # expire. Drawing an event on the grid is the ordinary way to make oneself
    # unavailable, so it is the write path that most needs the drop. Both
    # `finalise_create_result/2` success clauses funnel through here, and the
    # failure clause does not, so a queued create is left alone.
    Availability.changed(user_id)

    {:ok, _status} = AttendeeNotifications.event_created(notify_event, attendees)

    # The provider's answer to the create is the only place the event's
    # server-side identity is free: after this it costs a sync. Both fields are
    # optional (a CalDAV server need not answer a PUT with an ETag, and no
    # provider is obliged to name the resource), so they travel as whatever the
    # provider reported, including nil.
    {:ok,
     %{
       uid: uid,
       creating: creating,
       start_at: start_at,
       end_at: end_at,
       provider: provider,
       provider_event_id: created.provider_event_id,
       written_calendar_id: created.calendar_id,
       etag: created.etag,
       default_booking_calendar_id: default_booking_calendar_id,
       reauth_required: reauth_required?,
       attendees: attendees,
       meeting_url: meeting_url,
       video_room_id: video_room_id,
       description: notify_event.description
     }}
  end

  # The calendar the provider wrote the event to: the one picked in the form,
  # else the integration's booking calendar, as the provider resolves it.
  defp written_calendar_id(%{calendar_id: calendar_id})
       when is_binary(calendar_id) and calendar_id != "",
       do: calendar_id

  defp written_calendar_id(creating) do
    case CalendarIntegrationQueries.get(creating.integration_id) do
      {:ok, %{default_booking_calendar_id: calendar_id}} when is_binary(calendar_id) ->
        calendar_id

      _no_booking_calendar ->
        "primary"
    end
  end

  defp provision_video_room(
         integration_id,
         event_details,
         %{user_id: user_id} = grid_event,
         extra_opts \\ []
       )
       when is_integer(integration_id) do
    opts =
      [
        integration_id: integration_id,
        event_details: event_details,
        meeting_id: grid_event.uid
      ] ++ extra_opts

    case VideoRooms.create_meeting_room(user_id, opts) do
      {:ok, %{room_data: room_data} = meeting_context} ->
        # Recorded as soon as the room exists, before the calendar write: a
        # room whose event never reaches the calendar still falls due.
        :ok =
          EventVideoRooms.record(
            meeting_context,
            Map.put(grid_event, :video_integration_id, integration_id)
          )

        %{
          # The description, the cached link and the invitees' notification
          # all publish one link that names nobody, so it is the shared one
          # rather than the bare room URL a token-enforcing server refuses.
          # See `EventVideo.join_link/2`.
          meeting_url: EventVideo.join_link(meeting_context, Map.get(grid_event, :start)),
          room_id: room_data.room_id,
          video_integration_id: integration_id
        }

      {:error, reason} ->
        Logger.warning("Failed to provision video room for new event",
          user_id: user_id,
          video_integration_id: integration_id,
          reason: LogFormat.reason(reason)
        )

        %{}
    end
  end

  defp build_description(existing, video_context),
    do: EventVideo.put_join_link(existing, nil, video_context[:meeting_url])

  # Returns `{provider, default_booking_calendar_id, reauth_required?}`.
  #
  # When the integration's credentials require re-encryption we still flag it
  # for reauth here (a database write that works regardless of process), but we
  # signal the user-facing "reconnect" condition by returning `true` rather than
  # sending a flash — this runs in a Task whose mailbox the LiveView never
  # reads. The web layer maps the flag to a flash.
  #
  # An integration already flagged (its provider refused the credentials) or
  # paused by the system gets the same signal: the booking client never writes
  # to either, so the event the user just created landed in another of their
  # calendars, and the one they picked is not back until they act.
  defp lookup_integration_metadata(integration_id) do
    case CalendarIntegrationQueries.get(integration_id) do
      {:ok, integration} ->
        {integration.provider, integration.default_booking_calendar_id,
         SystemPause.awaiting_owner?(integration)}

      {:error, :requires_reencryption, integration} ->
        ReauthHandling.flag(:calendar, integration)
        {nil, nil, true}

      {:error, _reason} ->
        {nil, nil, false}
    end
  end
end
