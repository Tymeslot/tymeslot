defmodule Tymeslot.GuestEmailTestHelpers do
  @moduledoc """
  A German host and what Ada Lovelace (`ada@example.com`), their German guest,
  has with them: a booking, a series, a poll. From those, every email a guest
  can get and the host's copy of each, rendered by the templates themselves.
  """

  import Tymeslot.AvailabilityTestHelpers, only: [create_always_bookable_profile: 1]
  import Tymeslot.Factory, only: [insert: 2]

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Swoosh.Email
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.Emails.SeriesBuilder
  alias Tymeslot.Emails.Templates.BookingPaymentRefunded.RefundContext
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.GuestSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Notifications.Email.CalendarEventDetails
  alias Tymeslot.Notifications.GuestNotifications
  alias Tymeslot.Polls.PollParticipantSchema
  alias Tymeslot.Polls.PollSchema
  alias Tymeslot.Polls.PollTimeSlotSchema
  alias Tymeslot.Repo

  alias Tymeslot.Emails.Templates.{
    AppointmentCancellation,
    AppointmentConfirmation,
    AppointmentReminder,
    AppointmentRescheduled,
    BookingEmailVerification,
    BookingPaymentRefunded,
    BookingRequestOutcome,
    BookingRequestReceived,
    CalendarInvitation,
    EventUpdateNotification,
    MeetingEndChanged,
    PollCancelled,
    PollDeadlineReminder,
    PollInvitation,
    PollNewTimes,
    PollParticipantLink,
    PollVoteReceipt,
    RescheduleRequest,
    RescheduleRequestLapsed,
    SeriesCancellation,
    SeriesConfirmation,
    SeriesRequest,
    SeriesRequestOutcome,
    VideoLinkReady
  }

  @guest_email "ada@example.com"
  @url "https://tymeslot.example.com/link/token"

  @doc """
  A German host with the given `guest_address_form`, `nil` for one who never
  chose, whose page is bookable at any time. Their user is under `:user`.
  """
  @spec german_host(String.t() | nil) :: map()
  def german_host(form) do
    host =
      create_always_bookable_profile(
        timezone: "Etc/UTC",
        profile: %{
          username: "address-#{System.unique_integer([:positive])}",
          full_name: "Grace Hopper",
          guest_address_form: form
        }
      )

    %{host | user: host.user |> Changeset.change(locale: "de") |> Repo.update!()}
  end

  @doc """
  Ada's hour-long German booking with `user`, starting `days` from now, `attrs`
  overriding. A `nil` user is a host whose account is gone.
  """
  @spec german_meeting(UserSchema.t() | nil, integer(), map()) :: MeetingSchema.t()
  def german_meeting(user, days \\ 3, attrs \\ %{}) do
    start_time = in_days(days)

    insert(
      :meeting,
      Map.merge(
        %{
          uid: UUID.generate(),
          organizer_user_id: user && user.id,
          organizer_name: "Grace Hopper",
          organizer_email: "grace@example.com",
          attendee_name: "Ada Lovelace",
          attendee_email: @guest_email,
          attendee_message: nil,
          attendee_locale: "de",
          attendee_timezone: "Europe/Berlin",
          description: "Projektplanung",
          location: "Video Call",
          meeting_url: "https://meet.example.com/raum",
          start_time: start_time,
          end_time: DateTime.add(start_time, 1, :hour),
          reminders: [%{value: 1, unit: "hours"}]
        },
        attrs
      )
    )
  end

  defp in_days(days), do: DateTime.add(DateTime.utc_now(:second), days, :day)

  @doc "A guest Ada brings to `meeting`."
  @spec invite_guest(MeetingSchema.t()) :: GuestSchema.t()
  def invite_guest(meeting) do
    {:ok, [guest]} = Guests.create_for_meeting(meeting.id, ["guest@example.com"])
    guest
  end

  defp moved(meeting) do
    earlier = &DateTime.add(&1, -1, :day)

    AppointmentBuilder.for_reschedule(meeting, %{
      start_time: earlier.(meeting.start_time),
      end_time: earlier.(meeting.end_time)
    })
  end

  @doc "The email details of Ada's German series of two weekly sessions with `user`."
  @spec german_series(UserSchema.t()) :: map()
  def german_series(user) do
    series =
      insert(:booking_series,
        organizer_user: user,
        attendee_email: @guest_email,
        attendee_locale: "de"
      )

    sessions =
      for position <- 1..2 do
        german_meeting(user, 7 * position, %{series_id: series.id, series_position: position})
      end

    series
    |> SeriesBuilder.build(sessions)
    |> Map.merge(%{
      cancelled_by: :attendee,
      decline_reason: "Urlaub",
      attendee_message: "Gern wöchentlich",
      approval_deadline_at: in_days(2),
      approval_urls: %{approve_url: @url, decline_url: @url}
    })
  end

  defp calendar_event_details(user) do
    user = Repo.preload(user, :profile, force: true)
    start_time = in_days(1)

    {:ok, details} =
      CalendarEventDetails.invitation_details(user, %{
        "event_title" => "Teamtreffen",
        "event_uid" => UUID.generate(),
        "event_start_at" => DateTime.to_iso8601(start_time),
        "event_end_at" => start_time |> DateTime.add(1, :hour) |> DateTime.to_iso8601()
      })

    details
  end

  @doc "An open poll of `user`'s with one time, and Ada, a German invitee who voted for it."
  @spec german_poll(UserSchema.t()) ::
          {PollSchema.t(), PollParticipantSchema.t(), PollTimeSlotSchema.t()}
  def german_poll(user) do
    poll =
      insert(:poll,
        user: user,
        deadline_at: in_days(2)
      )

    slot = insert(:poll_time_slot, poll: poll)
    invitee = insert(:poll_participant, poll: poll, email: @guest_email, locale: "de")
    insert(:poll_vote, participant: invitee, time_slot: slot)

    {Repo.preload(poll, [:time_slots, user: :profile], force: true),
     Repo.preload(invitee, :votes), slot}
  end

  defp refund(form) do
    %RefundContext{
      attendee_email: @guest_email,
      attendee_name: "Ada",
      host_name: "Grace Hopper",
      host_email: "grace@example.com",
      meeting_title: "Beratung",
      amount_cents: 5000,
      refunded_amount_cents: 5000,
      currency: "eur",
      is_full_refund?: true,
      locale: "de",
      address_form: form
    }
  end

  @doc """
  Every email a guest of `user` can get, as `{template, case, email}`. A new
  guest template is added here; `Tymeslot.Emails.FormOfAddressTest` fails until
  it is.
  """
  @spec guest_emails(UserSchema.t()) :: [{module(), atom(), Email.t()}]
  def guest_emails(user) do
    meeting = german_meeting(user)

    booking_emails(meeting) ++
      request_emails(user, meeting) ++
      series_emails(user) ++ calendar_event_emails(user) ++ poll_emails(user)
  end

  defp booking_emails(meeting) do
    details = AppointmentBuilder.from_meeting(meeting)
    invited = invite_guest(meeting)
    guest = GuestNotifications.guest_details(details, invited)
    moved = moved(meeting)
    guest_moved = GuestNotifications.guest_details(moved, invited)
    ended = %{original_end_time: DateTime.add(meeting.end_time, -15, :minute)}

    [
      {AppointmentConfirmation, :attendee,
       AppointmentConfirmation.render(:attendee, @guest_email, details)},
      {AppointmentConfirmation, :guest,
       AppointmentConfirmation.render(:guest, @guest_email, guest)},
      {AppointmentReminder, :attendee,
       AppointmentReminder.render(:attendee, @guest_email, details)},
      {AppointmentReminder, :guest, AppointmentReminder.render(:guest, @guest_email, guest)},
      {AppointmentRescheduled, :attendee,
       AppointmentRescheduled.render(:attendee, @guest_email, moved)},
      {AppointmentRescheduled, :guest,
       AppointmentRescheduled.render(:guest, @guest_email, guest_moved)},
      {AppointmentCancellation, :attendee,
       AppointmentCancellation.render(:attendee, @guest_email, details)},
      {AppointmentCancellation, :seat_given_up,
       AppointmentCancellation.render(
         :attendee,
         @guest_email,
         Map.put(details, :seat_given_up, true)
       )},
      {AppointmentCancellation, :guest,
       AppointmentCancellation.render(:guest, @guest_email, guest)},
      {MeetingEndChanged, :attendee,
       MeetingEndChanged.render(:attendee, @guest_email, Map.merge(details, ended))},
      {MeetingEndChanged, :guest,
       MeetingEndChanged.render(:guest, @guest_email, Map.merge(guest, ended))},
      {VideoLinkReady, :attendee, VideoLinkReady.render(:attendee, @guest_email, details)},
      {VideoLinkReady, :guest, VideoLinkReady.render(:guest, @guest_email, guest)}
    ]
  end

  defp request_emails(user, meeting) do
    held =
      german_meeting(user, 4, %{
        status: :awaiting_approval,
        approval_deadline_at: in_days(1),
        verification_deadline_at: DateTime.add(DateTime.utc_now(:second), 30, :minute)
      })

    seat =
      insert(:participant,
        meeting: meeting,
        locale: "de",
        verification_deadline_at: held.verification_deadline_at
      )

    [
      {BookingRequestReceived, :request, BookingRequestReceived.render(held)},
      {BookingRequestOutcome, :declined, BookingRequestOutcome.render(:declined, held)},
      {BookingRequestOutcome, :expired, BookingRequestOutcome.render(:expired, held)},
      {BookingEmailVerification, :booking, BookingEmailVerification.render(held, @url)},
      {BookingEmailVerification, :seat, BookingEmailVerification.render_seat(held, seat, @url)},
      {BookingPaymentRefunded, :refund, BookingPaymentRefunded.render(refund(:informal))},
      {RescheduleRequest, :request, RescheduleRequest.render(meeting)},
      {RescheduleRequestLapsed, :lapsed, RescheduleRequestLapsed.render(meeting)}
    ]
  end

  defp series_emails(user) do
    series = german_series(user)

    [
      {SeriesConfirmation, :attendee, SeriesConfirmation.render(:attendee, @guest_email, series)},
      {SeriesCancellation, :attendee, SeriesCancellation.render(:attendee, @guest_email, series)},
      {SeriesRequest, :attendee, SeriesRequest.render(:attendee, @guest_email, series)},
      {SeriesRequestOutcome, :declined,
       SeriesRequestOutcome.render(:declined, @guest_email, series)},
      {SeriesRequestOutcome, :expired,
       SeriesRequestOutcome.render(:expired, @guest_email, series)}
    ]
  end

  defp calendar_event_emails(user) do
    event = calendar_event_details(user)

    [
      {EventUpdateNotification, :update,
       EventUpdateNotification.render(
         @guest_email,
         Map.put(event, :changes, [{:location, "Raum A", "Raum B"}])
       )},
      {CalendarInvitation, :request, CalendarInvitation.render(@guest_email, event)},
      {CalendarInvitation, :cancel,
       CalendarInvitation.render(@guest_email, Map.put(event, :method, :cancel))}
    ]
  end

  defp poll_emails(user) do
    {poll, invitee, slot} = german_poll(user)

    [
      {PollInvitation, :invitation, PollInvitation.render(poll, invitee, @url)},
      {PollNewTimes, :new_times, PollNewTimes.render(poll, invitee, [slot], @url)},
      {PollCancelled, :cancelled, PollCancelled.render(poll, invitee)},
      {PollDeadlineReminder, :reminder, PollDeadlineReminder.render(poll, invitee, @url)},
      {PollParticipantLink, :link, PollParticipantLink.render(poll, invitee, @url)},
      {PollVoteReceipt, :receipt, PollVoteReceipt.render(poll, invitee, @url)}
    ]
  end

  @doc """
  The host's own copy of every template that writes to both, as
  `{template, email}`.
  """
  @spec host_emails(UserSchema.t()) :: [{module(), Email.t()}]
  def host_emails(user) do
    meeting = german_meeting(user)
    details = AppointmentBuilder.from_meeting(meeting)
    series = german_series(user)
    host = user.email

    [
      {AppointmentConfirmation, AppointmentConfirmation.render(:organizer, host, details)},
      {AppointmentReminder, AppointmentReminder.render(:organizer, host, details)},
      {AppointmentRescheduled, AppointmentRescheduled.render(:organizer, host, moved(meeting))},
      {AppointmentCancellation, AppointmentCancellation.render(:organizer, host, details)},
      {SeriesConfirmation, SeriesConfirmation.render(:organizer, host, series)},
      {SeriesCancellation, SeriesCancellation.render(:organizer, host, series)},
      {SeriesRequest, SeriesRequest.render(:organizer, host, series)}
    ]
  end
end
