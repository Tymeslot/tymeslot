defmodule TymeslotWeb.MeetingRequestLive.View do
  @moduledoc """
  Markup for the page a host answers a booking request on.

  Split from the LiveView so the state machine and the markup can each be read
  without scrolling past the other. The request is either open, or it has
  already been approved, declined, expired, lapsed (the deadline passed but
  the expiry sweep has not yet caught up), too late to answer (the meeting's
  own start time passed), or the link is not one we can read.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Profiles
  alias Tymeslot.Utils.DateTimeUtils
  alias Tymeslot.Utils.LocaleFormat
  alias Tymeslot.Validation.Constraints
  alias TymeslotWeb.Components.CoreComponents.Containers
  alias TymeslotWeb.Themes.Shared.LocalizationHelpers

  attr :state, :atom, required: true
  attr :meeting, :map, default: nil
  attr :choosing, :atom, default: :approve
  attr :decline_reason, :string, default: ""
  attr :series_sessions, :list, default: nil

  @spec page(map()) :: Phoenix.LiveView.Rendered.t()
  def page(assigns) do
    ~H"""
    <div class="min-h-screen bg-tymeslot-50 px-4 py-12">
      <div class="mx-auto w-full max-w-2xl">
        <.glass_morphism_card>
          <div class="p-6 sm:p-8">
            <.outcome
              :if={@state != :awaiting}
              state={@state}
              meeting={@meeting}
              count={session_count(@series_sessions)}
            />
            <.open_request
              :if={@state == :awaiting}
              meeting={@meeting}
              sessions={@series_sessions}
              choosing={@choosing}
              decline_reason={@decline_reason}
            />
          </div>
        </.glass_morphism_card>
      </div>
    </div>
    """
  end

  attr :meeting, :map, required: true
  attr :sessions, :list, default: nil, doc: "every session of a series request, or nil"
  attr :choosing, :atom, required: true
  attr :decline_reason, :string, required: true

  defp open_request(assigns) do
    assigns = assign(assigns, :count, session_count(assigns.sessions))

    ~H"""
    <div>
      <.section_header
        level={1}
        title={dgettext("dashboard_booking_requests", "Booking request")}
        icon="hero-inbox-arrow-down"
      />

      <p class="mt-2 text-token-base text-tymeslot-600">
        {dgettext("dashboard_booking_requests", "%{name} would like to book time with you.",
          name: @meeting.attendee_name
        )}
      </p>

      <div class="mt-6 space-y-4">
        <.detail_line
          :if={!@sessions}
          icon="hero-calendar"
          label={dgettext("dashboard_booking_requests", "When")}
        >
          {when_line(@meeting)}
        </.detail_line>
        <%!-- A series request is answered whole, so every session it holds
             is shown before the host answers for all of them. --%>
        <.detail_line
          :if={@sessions}
          icon="hero-calendar"
          label={
            dngettext("dashboard_booking_requests", "%{count} session", "%{count} sessions", @count)
          }
        >
          <ol class="space-y-1" data-testid="request-sessions">
            <li :for={session <- @sessions} id={"request-session-#{session.id}"}>
              {when_line(session)}
            </li>
          </ol>
        </.detail_line>
        <.detail_line icon="hero-clock" label={dgettext("dashboard_booking_requests", "Duration")}>
          {duration_line(@meeting)}
        </.detail_line>
        <.detail_line icon="hero-tag" label={dgettext("dashboard_booking_requests", "Type")}>
          {@meeting.meeting_type || dgettext("dashboard_booking_requests", "Meeting")}
        </.detail_line>
        <.detail_line icon="hero-user" label={dgettext("dashboard_booking_requests", "From")}>
          {from_line(@meeting)}
        </.detail_line>
        <.detail_line
          :if={@meeting.unnamed_guests > 0}
          icon="hero-user-group"
          label={dgettext("dashboard_booking_requests", "Booked for")}
        >
          {dngettext(
            "dashboard_booking_requests",
            "%{count} person",
            "%{count} people",
            @meeting.unnamed_guests + 1
          )}
        </.detail_line>
        <.detail_line
          :if={@meeting.attendee_message not in [nil, ""]}
          icon="hero-chat-bubble-left-ellipsis"
          label={dgettext("dashboard_booking_requests", "Message")}
        >
          {@meeting.attendee_message}
        </.detail_line>
      </div>

      <.info_box :if={@meeting.approval_deadline_at} variant={:warning} class="mt-6">
        {if @sessions,
          do:
            dgettext(
              "dashboard_booking_requests",
              "If you don't answer by %{deadline}, this request lapses and every session is released.",
              deadline: deadline_line(@meeting)
            ),
          else:
            dgettext(
              "dashboard_booking_requests",
              "If you don't answer by %{deadline}, this request lapses and the slot is released.",
              deadline: deadline_line(@meeting)
            )}
      </.info_box>

      <div class="mt-8 flex flex-wrap gap-3">
        <.action_button
          variant={:primary}
          phx-click="approve"
          phx-disable-with={dgettext("dashboard_booking_requests", "Approving...")}
          data-testid="approve-request"
        >
          {approve_label(@count)}
        </.action_button>

        <.action_button
          :if={@choosing != :decline}
          variant={:outline}
          phx-click="choose"
          phx-value-intent="decline"
        >
          {dgettext("dashboard_booking_requests", "Decline")}
        </.action_button>
      </div>

      <div :if={@choosing == :decline} class="mt-6 border-t border-tymeslot-200 pt-6">
        <form id="decline-request-form" phx-submit="decline" novalidate>
          <.input
            type="textarea"
            name="reason"
            value={@decline_reason}
            label={dgettext("dashboard_booking_requests", "Reason (optional)")}
            placeholder={
              dgettext("dashboard_booking_requests", "Shared with %{name}.",
                name: @meeting.attendee_name
              )
            }
            maxlength={Constraints.decline_reason_max_length()}
          />

          <div class="mt-4 flex flex-wrap gap-3">
            <.action_button
              type="submit"
              variant={:danger}
              phx-disable-with={dgettext("dashboard_booking_requests", "Declining...")}
              data-testid="decline-request"
            >
              {decline_label(@count)}
            </.action_button>

            <.action_button
              variant={:secondary}
              type="button"
              phx-click="choose"
              phx-value-intent="approve"
            >
              {dgettext("dashboard_booking_requests", "Back")}
            </.action_button>
          </div>
        </form>
      </div>
    </div>
    """
  end

  attr :state, :atom, required: true
  attr :meeting, :map, default: nil
  attr :count, :integer, default: nil, doc: "how many sessions a series request answered"

  defp outcome(assigns) do
    ~H"""
    <div class="text-center">
      <Containers.icon_badge icon={outcome_icon(@state)} />

      <h1 class="display-md mt-6">{outcome_title(@state)}</h1>

      <p class="mt-3 text-token-base text-tymeslot-600">
        {outcome_body(@state, @meeting, @count)}
      </p>
    </div>
    """
  end

  defp outcome_icon(:approved), do: "hero-check-circle"
  defp outcome_icon(:declined), do: "hero-x-circle"
  defp outcome_icon(:expired), do: "hero-clock"
  defp outcome_icon(:lapsed), do: "hero-clock"
  defp outcome_icon(:too_late), do: "hero-clock"
  defp outcome_icon(_state), do: "hero-question-mark-circle"

  defp outcome_title(:approved), do: dgettext("dashboard_booking_requests", "Booking confirmed")
  defp outcome_title(:declined), do: dgettext("dashboard_booking_requests", "Booking declined")
  defp outcome_title(:expired), do: dgettext("dashboard_booking_requests", "Request expired")
  defp outcome_title(:lapsed), do: dgettext("dashboard_booking_requests", "Deadline passed")
  defp outcome_title(:too_late), do: dgettext("dashboard_booking_requests", "Too late to answer")
  defp outcome_title(_state), do: dgettext("dashboard_booking_requests", "Link not recognised")

  defp session_count(nil), do: nil
  defp session_count(sessions), do: length(sessions)

  defp approve_label(nil), do: dgettext("dashboard_booking_requests", "Approve booking")

  defp approve_label(count),
    do:
      dngettext(
        "dashboard_booking_requests",
        "Approve all %{count} session",
        "Approve all %{count} sessions",
        count
      )

  defp decline_label(nil), do: dgettext("dashboard_booking_requests", "Decline booking")

  defp decline_label(count),
    do:
      dngettext(
        "dashboard_booking_requests",
        "Decline all %{count} session",
        "Decline all %{count} sessions",
        count
      )

  defp outcome_body(:approved, meeting, count) when is_integer(count) do
    dngettext(
      "dashboard_booking_requests",
      "%{name} has been sent the confirmation for all %{count} session.",
      "%{name} has been sent the confirmation for all %{count} sessions.",
      count,
      name: attendee_name(meeting)
    )
  end

  defp outcome_body(:declined, meeting, count) when is_integer(count) do
    dngettext(
      "dashboard_booking_requests",
      "All %{count} session is free again and %{name} has been told.",
      "All %{count} sessions are free again and %{name} has been told.",
      count,
      name: attendee_name(meeting)
    )
  end

  defp outcome_body(state, meeting, _count), do: outcome_body(state, meeting)

  defp outcome_body(:approved, meeting) do
    dgettext(
      "dashboard_booking_requests",
      "%{name} has been sent the confirmation and the calendar invite.",
      name: attendee_name(meeting)
    )
  end

  defp outcome_body(:declined, meeting) do
    dgettext("dashboard_booking_requests", "The slot is free again and %{name} has been told.",
      name: attendee_name(meeting)
    )
  end

  defp outcome_body(:expired, meeting) do
    dgettext(
      "dashboard_booking_requests",
      "Nobody answered in time, so the slot was released and %{name} was told.",
      name: attendee_name(meeting)
    )
  end

  # The deadline has passed but the expiry sweep has not yet run, so the
  # meeting row still reads :awaiting_approval. Distinct from `:expired`
  # (the sweep already released it) so the host is never told the slot is
  # free again before it actually is.
  defp outcome_body(:lapsed, meeting) do
    dgettext(
      "dashboard_booking_requests",
      "The deadline to answer this request has passed, so it can no longer be confirmed. The slot will be released shortly; %{name} has not been told yet.",
      name: attendee_name(meeting)
    )
  end

  defp outcome_body(:too_late, _meeting) do
    dgettext(
      "dashboard_booking_requests",
      "This meeting's start time has passed, so it can no longer be confirmed."
    )
  end

  defp outcome_body(_state, _meeting) do
    dgettext(
      "dashboard_booking_requests",
      "This link is no longer valid. It may have expired, or the request may have been removed."
    )
  end

  defp attendee_name(nil), do: dgettext("dashboard_booking_requests", "the person who booked")

  defp attendee_name(%{attendee_name: nil}),
    do: dgettext("dashboard_booking_requests", "the person who booked")

  defp attendee_name(%{attendee_name: name}), do: name

  defp when_line(meeting), do: displayed(meeting.start_time, host_timezone(meeting))

  defp deadline_line(meeting), do: displayed(meeting.approval_deadline_at, host_timezone(meeting))

  # The host is the one reading this page, and everywhere else a host looks
  # at a meeting's time (the dashboard, the approval-request email) it
  # renders in the host's own zone, never the invitee's. This page follows
  # that convention for both the meeting time and the answer deadline,
  # the deadline especially, since it is a promise made to the host on the
  # host's own clock. Mirrors `host_timezone/1` in
  # `Tymeslot.Emails.Templates.BookingApprovalRequest`, which resolves the
  # same way for the equivalent email.
  defp host_timezone(%{organizer_user_id: nil}), do: Profiles.get_default_timezone()
  defp host_timezone(%{organizer_user_id: user_id}), do: Profiles.get_user_timezone(user_id)

  defp displayed(nil, _timezone), do: dgettext("dashboard_booking_requests", "Not set")

  defp displayed(datetime, timezone) do
    {local, zone} = DateTimeUtils.shift_or_utc(datetime, timezone)

    "#{LocaleFormat.format_weekday_datetime(local, Gettext.get_locale(TymeslotWeb.Gettext))} (#{zone})"
  end

  defp duration_line(%{duration: nil}), do: dgettext("dashboard_booking_requests", "Not set")
  defp duration_line(%{duration: minutes}), do: LocalizationHelpers.format_duration(minutes)

  defp from_line(meeting), do: "#{meeting.attendee_name} (#{meeting.attendee_email})"
end
