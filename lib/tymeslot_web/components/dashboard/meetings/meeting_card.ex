defmodule TymeslotWeb.Components.Dashboard.Meetings.MeetingCard do
  @moduledoc """
  One booking on the Meetings page: who booked, which meeting type, when, how
  to reach them, their guests, notes and answers, reminders, and the actions
  the booking allows.
  """
  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.BookingSeries
  alias Tymeslot.Clock
  alias Tymeslot.CustomFields.AnswerRenderer
  alias Tymeslot.Emails.Shared.BookingRequestLocation
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.HostManaged
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.MeetingTypes
  alias TymeslotWeb.Components.CoreComponents.Buttons
  alias TymeslotWeb.Components.CoreComponents.Containers
  alias TymeslotWeb.Components.CoreComponents.Feedback
  alias TymeslotWeb.Components.CoreComponents.Icons
  alias TymeslotWeb.Components.Dashboard.Meetings.GuestStatusPill
  alias TymeslotWeb.Components.Dashboard.Meetings.Helpers
  alias TymeslotWeb.Components.Dashboard.Meetings.MeetingActions
  alias TymeslotWeb.Components.Dashboard.Meetings.MeetingStatusBadge
  alias TymeslotWeb.Components.Dashboard.Meetings.ParticipantPaymentPill
  alias TymeslotWeb.Components.Dashboard.Meetings.RemindersSection

  attr :meeting, :map, required: true
  attr :profile, :any, required: false
  attr :time_format, :string, required: true
  attr :cancelling_meeting, :any, required: false
  attr :sending_reschedule, :any, required: false

  attr :answering_request, :any,
    default: MapSet.new(),
    doc: "the ids of the requests whose answer is in flight"

  attr :move_offer, :map, default: nil
  attr :target, :any, required: true

  @spec meeting_card(map()) :: Phoenix.LiveView.Rendered.t()
  def meeting_card(assigns) do
    timezone = Helpers.get_meeting_timezone(assigns.meeting, assigns[:profile])

    assigns =
      assign(assigns,
        timezone: timezone,
        guests: guest_list(assigns.meeting),
        group?: Helpers.group_meeting?(assigns.meeting),
        managed?: HostManaged.managed?(assigns.meeting),
        from_poll?: from_poll?(assigns.meeting),
        participants: Helpers.participants(assigns.meeting),
        answered_fields: answered_fields(assigns.meeting),
        booking_page: booking_page(assigns.meeting),
        series_place: BookingSeries.place(assigns.meeting),
        request_sessions: BookingSeries.request_sessions(assigns.meeting)
      )

    ~H"""
    <Containers.card>
      <.calendar_sync_banner
        :if={
          @meeting.calendar_sync_status in [:externally_deleted, :externally_modified] and
            is_nil(@meeting.calendar_sync_status_dismissed_at)
        }
        meeting={@meeting}
        move_offer={@move_offer}
        timezone={@timezone}
        time_format={@time_format}
        target={@target}
      />
      <div class="flex flex-col lg:flex-row lg:items-center justify-between gap-8">
        <div class="flex-1 min-w-0">
          <div class="flex items-center gap-3 flex-wrap mb-6">
            <h2 class="text-token-lg font-semibold text-tymeslot-900">
              {meeting_title(@meeting)}
            </h2>
            <span
              :if={@meeting.attendee_company}
              class="text-token-sm font-bold text-tymeslot-400 bg-tymeslot-50 px-3 py-1 rounded-token-lg"
            >
              {@meeting.attendee_company}
            </span>
            <MeetingStatusBadge.status_badges meeting={@meeting} />
            <.series_badge :if={@series_place} place={@series_place} />
            <%!-- The booking page it came through; nothing for the host's
                 own page, or for a page deleted since. --%>
            <Feedback.pill
              :if={@booking_page}
              tone={:neutral}
              size={:sm}
              icon="hero-window"
              data-testid="booking-page-tag"
            >
              {dgettext("dashboard_bookings", "via %{page}", page: @booking_page.name)}
            </Feedback.pill>
            <Feedback.pill
              :if={@managed? and @from_poll?}
              tone={:brand}
              size={:sm}
              icon="hero-hand-raised"
              data-testid="poll-meeting-badge"
            >
              {dgettext("dashboard_bookings", "Poll")}
            </Feedback.pill>
            <%!-- Created by the host with no main participant (Quick Add). --%>
            <Feedback.pill
              :if={@managed? and not @from_poll?}
              tone={:brand}
              size={:sm}
              icon="hero-user-group"
              data-testid="host-managed-badge"
            >
              {dgettext("dashboard_bookings", "Managed by you")}
            </Feedback.pill>
            <Feedback.pill
              :if={@group?}
              tone={:brand}
              size={:sm}
              icon="hero-users"
              data-testid="group-seats-badge"
            >
              {seats_label(@meeting, @guests)}
            </Feedback.pill>
            <Feedback.pill
              :if={registration_closed?(@meeting)}
              tone={:danger}
              size={:sm}
              icon="hero-lock-closed"
              data-testid="registration-closed-badge"
            >
              {dgettext("dashboard_bookings", "Registration closed")}
            </Feedback.pill>
            <Feedback.pill
              :if={Meetings.organizer_join_url(@meeting)}
              tone={:info}
              size={:sm}
              icon="hero-video-camera"
            >
              {dgettext("dashboard_bookings", "Video Call")}
            </Feedback.pill>
          </div>

          <div class="grid grid-cols-1 md:grid-cols-2 gap-6">
            <Containers.detail_line
              variant={:tile}
              icon="hero-calendar-days"
              label={dgettext("dashboard_bookings", "Date & Time")}
              data-testid="meeting-date-time"
            >
              {Helpers.format_meeting_date(@meeting, @timezone)}
              <span class="block text-turquoise-600">
                {Helpers.format_meeting_time(@meeting, @timezone, @time_format)}
              </span>
            </Containers.detail_line>
            <%!-- A meeting from a poll carries the poll's title as its type,
                 which already heads the card. --%>
            <Containers.detail_line
              :if={@meeting.meeting_type && !@managed?}
              variant={:tile}
              icon="hero-squares-2x2"
              label={dgettext("dashboard_bookings", "Meeting type")}
              data-testid="meeting-type"
            >
              {@meeting.meeting_type}
            </Containers.detail_line>
            <%!-- Where the meeting takes place, whether the booker chose it or
                 the host set it in Quick Add. A video meeting has its own
                 pill above. --%>
            <Containers.detail_line
              :if={place(@meeting)}
              variant={:tile}
              icon="hero-map-pin"
              label={dgettext("dashboard_bookings", "Location")}
              data-testid="meeting-location"
            >
              {place(@meeting)}
            </Containers.detail_line>
            <%!-- A group slot has no single attendee: every booker is listed
                 in the participants panel below. Nor has a meeting from a
                 poll: everyone on it is a guest, listed below, the person in
                 its attendee fields included. --%>
            <Containers.detail_line
              :if={!@group? && !@managed? && @meeting.attendee_email}
              variant={:tile}
              tone={:info}
              icon="hero-envelope"
              label={dgettext("dashboard_bookings", "Attendee Email")}
            >
              <a
                href={"mailto:#{@meeting.attendee_email}"}
                class="hover:text-turquoise-600 transition-colors"
              >
                {@meeting.attendee_email}
              </a>
            </Containers.detail_line>
            <Containers.detail_line
              :if={!@group? && @meeting.unnamed_guests > 0}
              variant={:tile}
              icon="hero-user-group"
              label={dgettext("dashboard_bookings", "Booked for")}
              data-testid="meeting-people"
            >
              {people_label(@meeting)}
            </Containers.detail_line>
          </div>

          <%!-- A series request is approved or declined whole, from any of
               its cards, so each lists every session the answer covers. --%>
          <.sub_panel
            :if={@request_sessions}
            icon="hero-arrow-path"
            title={
              dngettext(
                "dashboard_booking_series",
                "Part of a request for %{count} session",
                "Part of a request for %{count} sessions",
                length(@request_sessions)
              )
            }
            data-testid="series-request-sessions"
          >
            <ol class="space-y-1.5">
              <li
                :for={session <- @request_sessions}
                class="text-token-sm font-medium text-tymeslot-700"
              >
                {Helpers.format_move_time(session, @timezone, @time_format)}
              </li>
            </ol>
          </.sub_panel>

          <%!-- Participants panel, group meetings only. The preload keeps to
               live participants, except on a cancelled meeting, where it also
               brings those who left the slot (released or moved their seat),
               marked as such. A paid seat says what its payment stands at. --%>
          <.sub_panel
            :if={@participants != []}
            icon="hero-users"
            title={dgettext("dashboard_bookings", "Participants")}
          >
            <ul class="space-y-2.5">
              <li
                :for={participant <- @participants}
                data-participant-id={participant.id}
                class="flex flex-wrap items-center justify-between gap-x-3 gap-y-2"
              >
                <span class="flex items-center gap-2.5 min-w-[10rem] flex-1">
                  <span class="flex h-7 w-7 flex-none items-center justify-center rounded-token-full bg-turquoise-100 text-token-xs font-bold uppercase text-turquoise-700">
                    {person_initial(participant)}
                  </span>
                  <span class="truncate text-token-sm font-medium text-tymeslot-700">
                    {participant.name}
                  </span>
                  <Feedback.pill
                    :if={participant.cancelled_at}
                    class="flex-none"
                    data-testid="participant-released"
                  >
                    {dgettext("dashboard_bookings", "Left this slot")}
                  </Feedback.pill>
                  <Feedback.pill
                    :if={participant.unnamed_guests > 0}
                    class="flex-none"
                    data-testid="participant-people"
                  >
                    {people_label(participant)}
                  </Feedback.pill>
                  <ParticipantPaymentPill.participant_payment_pill payment={
                    participant.booking_payment
                  } />
                </span>
                <span class="flex flex-wrap items-center gap-x-3 gap-y-2 min-w-0">
                  <a
                    href={"mailto:#{participant.email}"}
                    class="truncate text-token-sm font-medium text-tymeslot-500 hover:text-turquoise-600 transition-colors"
                  >
                    {participant.email}
                  </a>
                  <%!-- A booker who booked a series of sessions: the series is
                       theirs, so it opens from their seat, not the session. --%>
                  <Buttons.action_button
                    :if={participant.series_id}
                    id={"view-series-seat-#{participant.id}"}
                    variant={:outline}
                    size={:sm}
                    icon="hero-queue-list"
                    class="flex-none"
                    phx-click="series:show"
                    phx-value-series={participant.series_id}
                    phx-target={@target}
                    aria-label={
                      dgettext("dashboard_booking_series", "View the series %{name} booked",
                        name: participant.name
                      )
                    }
                  >
                    {dgettext("dashboard_booking_series", "View series")}
                  </Buttons.action_button>
                </span>
              </li>
            </ul>
          </.sub_panel>

          <.sub_panel
            :if={@guests != []}
            icon="hero-user-group"
            title={dgettext("dashboard_bookings", "Guests")}
          >
            <:aside>{guest_summary_label(@guests)}</:aside>
            <ul class="space-y-2.5">
              <li :for={guest <- @guests} class="flex items-center justify-between gap-3">
                <span class="flex items-center gap-2.5 min-w-0">
                  <span class="flex h-7 w-7 flex-none items-center justify-center rounded-token-full bg-turquoise-100 text-token-xs font-bold uppercase text-turquoise-700">
                    {person_initial(guest)}
                  </span>
                  <span class="truncate text-token-sm font-medium text-tymeslot-700">
                    {guest.name || guest.email}
                  </span>
                </span>
                <GuestStatusPill.guest_status_pill status={guest.status} />
              </li>
            </ul>
          </.sub_panel>

          <.sub_panel
            :if={@meeting.attendee_message && @meeting.attendee_message != ""}
            icon="hero-pencil-square"
            title={dgettext("dashboard_bookings", "Meeting Notes")}
          >
            <p class="text-tymeslot-600 font-medium leading-relaxed">{@meeting.attendee_message}</p>
          </.sub_panel>

          <.sub_panel
            :if={@answered_fields != []}
            icon="hero-list-bullet"
            title={dgettext("dashboard_bookings", "Custom answers")}
          >
            <dl class="space-y-3">
              <div
                :for={field <- @answered_fields}
                class="grid grid-cols-1 md:grid-cols-[1fr_2fr] gap-x-6 gap-y-1"
              >
                <dt class="text-token-sm font-semibold text-tymeslot-500">
                  {field["label"]}
                </dt>
                <dd class="text-token-sm text-tymeslot-700 font-medium">
                  {AnswerRenderer.render(field, @meeting.custom_field_answers[field["id"]])}
                </dd>
              </div>
            </dl>
          </.sub_panel>
          <RemindersSection.reminders_section meeting={@meeting} />
        </div>

        <MeetingActions.action_bar
          meeting={@meeting}
          series?={@series_place != nil}
          request_count={@request_sessions && length(@request_sessions)}
          target={@target}
          answering_request={@answering_request}
          cancelling_meeting={@cancelling_meeting}
        />
      </div>
    </Containers.card>
    """
  end

  attr :place, :any, required: true

  # Which session of its series a booking is. A group session has none: the
  # series is one booker's seats, opened from their entry in the participants.
  defp series_badge(%{place: {position, count}} = assigns) do
    assigns = assign(assigns, position: position, count: count)

    ~H"""
    <Feedback.pill tone={:brand} size={:sm} icon="hero-arrow-path" data-testid="series-badge">
      {dgettext("dashboard_booking_series", "Session %{position} of %{count}",
        position: @position,
        count: @count
      )}
    </Feedback.pill>
    """
  end

  attr :icon, :string, required: true
  attr :title, :string, required: true
  attr :rest, :global
  slot :aside, doc: "A short note at the far end of the header, such as a count"
  slot :inner_block, required: true

  @doc """
  A tinted panel inside a card, under a small icon and an uppercase title, for
  a secondary block of the card's content (guests, notes, answers).
  """
  @spec sub_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def sub_panel(assigns) do
    ~H"""
    <section class="mt-8 p-5 bg-tymeslot-50/50 rounded-token-2xl border-2 border-tymeslot-50" {@rest}>
      <div class="flex items-center justify-between gap-4 mb-4">
        <div class="flex items-center gap-4">
          <div class="w-8 h-8 rounded-token-lg bg-white shadow-sm flex items-center justify-center shrink-0 border border-tymeslot-100">
            <Icons.icon name={@icon} class="w-4 h-4 text-tymeslot-400" />
          </div>
          <h3 class="text-token-base font-semibold text-tymeslot-900">
            {@title}
          </h3>
        </div>
        <span :if={@aside != []} class="text-token-sm font-bold text-tymeslot-500">
          {render_slot(@aside)}
        </span>
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end

  attr :meeting, :map, required: true
  attr :move_offer, :map, default: nil
  attr :timezone, :string, required: true
  attr :time_format, :string, required: true
  attr :target, :any, required: true

  defp calendar_sync_banner(assigns) do
    ~H"""
    <div class={[
      "flex flex-col sm:flex-row sm:items-start sm:justify-between gap-4 rounded-token-2xl px-5 py-4 mb-6 border-2",
      if(@meeting.calendar_sync_status == :externally_deleted,
        do: "bg-red-50 border-red-200 text-red-800",
        else: "bg-amber-50 border-amber-200 text-amber-800"
      )
    ]}>
      <p class="font-medium text-token-sm">
        <span :if={@meeting.calendar_sync_status == :externally_deleted}>
          {dgettext(
            "dashboard_bookings",
            "This meeting's event was deleted from your external calendar."
          )}
        </span>
        <span :if={@meeting.calendar_sync_status != :externally_deleted}>
          {dgettext(
            "dashboard_bookings",
            "This meeting's event was rescheduled in your external calendar."
          )}
        </span>
      </p>
      <div class="flex flex-wrap sm:justify-end gap-2 sm:shrink-0">
        <Buttons.action_button
          :if={@move_offer}
          variant={:primary}
          size={:sm}
          class="whitespace-normal"
          phx-click="show_calendar_move_modal"
          phx-value-id={@meeting.id}
          phx-target={@target}
        >
          {dgettext("dashboard_bookings", "Move booking to %{time}",
            time: Helpers.format_move_time(@move_offer, @timezone, @time_format)
          )}
        </Buttons.action_button>
        <Buttons.action_button
          variant={:outline}
          size={:sm}
          phx-click="dismiss_calendar_sync_banner"
          phx-value-id={@meeting.id}
          phx-target={@target}
        >
          {dgettext("dashboard_bookings", "Dismiss")}
        </Buttons.action_button>
      </div>
    </div>
    """
  end

  # The custom-field questions this booking actually answered.
  defp answered_fields(meeting) do
    Enum.filter(meeting.custom_fields_snapshot, fn field ->
      AnswerRenderer.render(field, meeting.custom_field_answers[field["id"]]) != ""
    end)
  end

  defp guest_list(%{guests: guests}) when is_list(guests), do: guests
  defp guest_list(_meeting), do: []

  # A cancelled group meeting holds no seats any more, so "0/3" would only
  # say that it is cancelled. What the host wants to know is how many people
  # were still booked when it was called off: the participants whose own seat
  # was never released (the host cancelled the slot, or its calendar event was
  # deleted), with the guests they were bringing. A slot cancelled because its last seat was released had nobody left.
  defp seats_label(%{status: :cancelled} = meeting, guests) do
    case Enum.filter(Helpers.participants(meeting), &is_nil(&1.cancelled_at)) do
      [] ->
        dgettext("dashboard_bookings", "Every spot was released")

      booked ->
        dngettext(
          "dashboard_bookings",
          "%{count} person was booked",
          "%{count} people were booked",
          Seats.seats_taken(booked, guests)
        )
    end
  end

  # Seats, not headcount. A booker who brings a guest occupies two of the
  # slot's seats, which is what the public booking page counts down and what
  # the organiser needs to read here: a card saying "1/4" beside a slot
  # advertising "2 seats left" is two answers to the same question. The one
  # exception is a seat still awaiting its booker's email confirmation: it
  # takes a place on the public page but is not counted here until it is
  # confirmed, as the organiser is not told of it before then.
  defp seats_label(meeting, guests) do
    dgettext("dashboard_bookings", "%{count}/%{capacity} seats taken",
      count: Seats.seats_taken(Helpers.participants(meeting), guests),
      capacity: meeting.capacity
    )
  end

  # The booker and the guests they gave as a number.
  defp people_label(%{unnamed_guests: guests}),
    do: dngettext("dashboard_bookings", "%{count} person", "%{count} people", guests + 1)

  # A planned session (`PlannedSessions`) that has not started yet but takes
  # no more sign-ups. Once it has started, the card's status says enough.
  defp registration_closed?(%{planned: true, status: status} = session)
       when status != :cancelled do
    now = Clock.utc_now()
    DateTime.compare(session.start_time, now) == :gt and not PlannedSessions.open?(session, now)
  end

  defp registration_closed?(_meeting), do: false

  # A solo card is titled after its attendee. A group card has no single
  # attendee, and a meeting from a poll has no booker (its attendee is a guest
  # like the others, `HostManaged`), so they are named after what was booked:
  # `title` is a required field on every meeting, snapshotted at creation, so
  # it survives the meeting type being edited or deleted.
  defp meeting_title(meeting) do
    if Helpers.group_meeting?(meeting) or HostManaged.managed?(meeting),
      do: group_title(meeting),
      else: solo_title(meeting)
  end

  defp solo_title(%{attendee_name: name}) when is_binary(name) and name != "", do: name
  defp solo_title(meeting), do: group_title(meeting)

  defp group_title(%{title: title}) when is_binary(title) and title != "", do: title
  defp group_title(_meeting), do: dgettext("dashboard_bookings", "Group booking")

  defp person_initial(%{name: name}) when is_binary(name) and name != "",
    do: name |> String.first() |> String.upcase()

  defp person_initial(%{email: email}) when is_binary(email) and email != "",
    do: email |> String.first() |> String.upcase()

  defp person_initial(_person), do: "?"

  defp guest_summary_label(guests) do
    summary = Meetings.guest_rsvp_summary(guests)

    dgettext("dashboard_bookings", "%{going} of %{total} going",
      going: summary.accepted,
      total: summary.total
    )
  end

  # A meeting the host manages either came from a poll they confirmed or was
  # created with no main participant. Only the first is labelled a poll.
  defp from_poll?(%{confirming_poll: %{id: _id}}), do: true
  defp from_poll?(_meeting), do: false

  # A video meeting has its own pill. One booked before `location_kind`
  # existed may hold an English placeholder an older release wrote in place
  # of a place, or its video link: "To be determined" and the link say
  # nothing the card does not, and the bare kind names read in the host's
  # language.
  defp place(%{location_kind: :video}), do: nil

  defp place(%{location_kind: nil} = meeting) do
    case {BookingRequestLocation.type(meeting),
          BookingRequestLocation.legacy_placeholder(meeting.location)} do
      {:video, _placeholder} -> nil
      {_type, :to_be_determined} -> nil
      {_type, :in_person} -> dgettext("dashboard_bookings", "In person")
      {_type, :phone} -> dgettext("dashboard_bookings", "Phone call")
      {_type, nil} -> written_place(meeting.location)
    end
  end

  # A default location label ("In person") reads in the dashboard's language.
  defp place(%{location: location, location_kind: kind})
       when is_binary(location) and location != "",
       do: MeetingTypes.display_location(location, kind)

  defp place(_meeting), do: nil

  defp written_place(location) when is_binary(location) and location != "", do: location
  defp written_place(_location), do: nil

  # Read only when loaded: a meeting refreshed on its own arrives without it,
  # and shows no tag rather than crashing.
  defp booking_page(%{booking_page: %{name: _name} = page}), do: page
  defp booking_page(_meeting), do: nil
end
