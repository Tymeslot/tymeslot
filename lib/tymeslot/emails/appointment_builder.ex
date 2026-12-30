defmodule Tymeslot.Emails.AppointmentBuilder do
  @moduledoc """
  Builds appointment details payloads for email templates and delivery adapters.
  """

  require Logger
  alias Tymeslot.AbuseReports
  alias Tymeslot.BookingPages
  alias Tymeslot.BookingPages.BookedThrough
  alias Tymeslot.Emails.HostClock
  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Emails.Shared.BookingRequestLocation
  alias Tymeslot.Emails.Shared.Formatting
  alias Tymeslot.EmailSending.Sender
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.Meetings.AttendeeView
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.HostManaged
  alias Tymeslot.Meetings.MeetingLinks
  alias Tymeslot.Meetings.MeetingLocation
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.Recipient
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.Meetings.VideoRoomJoinUrls
  alias Tymeslot.MeetingTypes.Reminders
  alias Tymeslot.Polls.PollQueries
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.GuestAddress
  alias Tymeslot.Utils.DateTimeUtils
  alias Tymeslot.Utils.UrlBuilder

  use Gettext, backend: TymeslotWeb.Gettext
  # Writes the reminder and contact lines an attendee's email shows, in the
  # attendee's language.
  use TymeslotWeb.Gettext.Audience, :guest

  @spec from_meeting(map(), map() | nil) :: Tymeslot.Emails.EmailService.appointment_details()
  def from_meeting(meeting, reminder_interval \\ nil) do
    build(meeting, reminder_interval)
  end

  @doc """
  Appointment details as `recipient` sees them.

  For a `:participant` recipient this overlays their own name, email, phone,
  company, message, timezone, locale, custom-field answers, tokenised seat
  URLs and their seat's own calendar identity (UID and SEQUENCE) onto the
  meeting before the payload is built. A date of a package has no seat URLs;
  its `:package_url` is the page managing all the dates. `:attendee` recipients see the
  meeting unchanged. See `Recipient.as_seen_by/2`.
  """
  @spec from_meeting(MeetingSchema.t(), Recipient.t(), map() | nil) ::
          Tymeslot.Emails.EmailService.appointment_details()
  def from_meeting(%MeetingSchema{} = meeting, %Recipient{} = recipient, reminder_interval) do
    meeting
    |> Recipient.as_seen_by(recipient)
    |> build(reminder_interval)
    |> with_seat_payment(recipient)
    |> with_seat_calendar(recipient)
    |> with_package_url(meeting, recipient)
  end

  @doc """
  Appointment details for a meeting moved from `original`, which carries the
  previous `start_time`, `end_time` and `attendee_video_url` (the meeting
  row no longer holds them), for the reschedule templates to show where the
  meeting moved from, in each party's timezone.
  """
  @spec for_reschedule(MeetingSchema.t(), map()) ::
          Tymeslot.Emails.EmailService.appointment_details()
  def for_reschedule(%MeetingSchema{} = meeting, original) do
    details = build(meeting, nil)

    Map.merge(details, %{
      original_date: DateTime.to_date(original.start_time),
      original_start_time: original.start_time,
      original_start_time_owner_tz:
        DateTimeUtils.convert_to_timezone(original.start_time, owner_timezone(meeting)),
      original_start_time_attendee_tz:
        DateTimeUtils.convert_to_timezone(original.start_time, details.attendee_timezone),
      original_end_time: original.end_time,
      original_attendee_video_url: Map.get(original, :attendee_video_url),
      is_rescheduled: true,
      rescheduled_at: DateTime.utc_now()
    })
  end

  @doc """
  Appointment details for a booking whose new time was approved after a
  reschedule sent it back into the approval gate. There is no previous time
  to compare with, so the templates leave out their "previously scheduled"
  line.
  """
  @spec for_reapproval(MeetingSchema.t()) :: Tymeslot.Emails.EmailService.appointment_details()
  def for_reapproval(%MeetingSchema{} = meeting) do
    meeting
    |> build(nil)
    |> Map.merge(%{is_rescheduled: true, rescheduled_at: DateTime.utc_now()})
  end

  @doc """
  The organiser's copy of an email about one seat of a group meeting.

  Built from the seat's participant, so the organiser is told who booked,
  left or moved (name, email, phone, company, message, answers), but never
  carries that participant's seat links: the organiser's way to act on the
  meeting is their dashboard, and the seat links are the participant's
  credentials. `:seats_taken` and `:capacity` say how full the slot is now: people
  booked, not the seats held for bookers still paying.
  """
  @spec for_organizer_of_seat(MeetingSchema.t(), Recipient.t()) ::
          Tymeslot.Emails.EmailService.appointment_details()
  def for_organizer_of_seat(%MeetingSchema{} = meeting, %Recipient{kind: :participant} = seat) do
    meeting
    |> from_meeting(seat, nil)
    |> with_original_texts()
    |> Map.merge(organizer_group_links())
    |> Map.merge(%{seats_taken: Seats.seats_taken(meeting.id), capacity: meeting.capacity})
  end

  @doc """
  The organiser's copy of a meeting-level email about a whole group meeting
  (its reminder, its cancellation): the slot itself, named after how many
  people are on it, guests included (`Tymeslot.Meetings.Seats.seats_taken/1`),
  in the organiser's own language, with its links pointing at the
  organiser's dashboard, since the public booking links are refused for a
  group meeting.
  """
  @spec for_organizer_of_group(MeetingSchema.t(), map() | nil) ::
          Tymeslot.Emails.EmailService.appointment_details()
  def for_organizer_of_group(%MeetingSchema{} = meeting, reminder \\ nil) do
    details = meeting |> from_meeting(reminder) |> with_original_texts()
    people = Seats.seats_taken(meeting.id)

    label =
      RecipientLocale.with_host(details.organizer_locale, fn ->
        dngettext("emails", "%{count} participant", "%{count} participants", people)
      end)

    details
    |> Map.merge(organizer_group_links())
    |> Map.put(:attendee_name, label)
  end

  @doc """
  The organiser's copy of `details` for `meeting`. For a meeting the host
  manages (`Tymeslot.Meetings.HostManaged.managed?/1`, one confirmed from a
  poll or made in the host's calendar without a main participant) nobody
  booked it: the person in its attendee fields is one of its guests.
  So the copy is about the meeting and its guests instead, named after its
  title (`:attendee_name`, which the organiser's templates name the other
  party by), with `:host_managed`, `:from_poll` (whether a poll was confirmed
  into it, which the confirmation says) and `:guests` (each
  `%{name:, email:}`, the name nil where the guest gave none) set, no
  attendee to reply to, and its links pointing at the dashboard, since the
  public booking links are refused for such a meeting. A booking whose
  meeting type leaves changes to the host carries no booking links either, and
  links to itself in the dashboard instead. Any other meeting's `details` come
  back unchanged.
  """
  @spec organizer_copy(map(), MeetingSchema.t()) :: map()
  def organizer_copy(details, %MeetingSchema{} = meeting) do
    details = with_original_texts(details)

    if HostManaged.managed?(meeting) do
      details
      |> Map.merge(organizer_group_links())
      |> Map.merge(%{
        host_managed: true,
        from_poll: PollQueries.confirmed_meeting?(meeting.id),
        guests:
          meeting.id
          |> GuestQueries.list_for_meeting()
          |> Enum.map(&%{name: &1.name, email: &1.email}),
        attendee_name: meeting.title,
        attendee_email: nil,
        attendee_phone: nil,
        attendee_company: nil,
        attendee_message: nil
      })
    else
      link_to_dashboard_without_booking_links(details)
    end
  end

  defp link_to_dashboard_without_booking_links(
         %{reschedule_url: nil, cancel_url: nil, view_url: view_url} = details
       ),
       do: Map.put(details, :dashboard_url, view_url)

  defp link_to_dashboard_without_booking_links(details), do: details

  @doc """
  `details` in the organiser's own wording. The payload is built for the
  attendee, in their language, and so carries the attendee's copies of the
  meeting type, description, location and questions (`AttendeeTexts`); the
  organiser reads the originals. `details` without an attendee copy come
  back unchanged.
  """
  @spec with_original_texts(map()) :: map()
  def with_original_texts(details),
    do: Map.merge(details, Map.get(details, :original_texts, %{}))

  defp organizer_group_links do
    %{
      cancel_url: nil,
      reschedule_url: nil,
      package_url: nil,
      view_url: nil,
      calendar_ics_url: nil,
      google_calendar_url: nil,
      dashboard_url: UrlBuilder.dashboard_url(:meetings)
    }
  end

  defp build(meeting, reminder_interval) do
    attendee_locale = RecipientLocale.attendee_locale(meeting)
    organizer_profile = organizer_profile(meeting)
    address_form = GuestAddress.of_profile(organizer_profile)

    RecipientLocale.with_guest(attendee_locale, address_form, fn ->
      owner_timezone = owner_timezone(meeting)
      attendee_timezone = attendee_timezone(meeting, owner_timezone)

      organizer_locale = RecipientLocale.locale_for_user_id(Map.get(meeting, :organizer_user_id))

      base_details = base_details(meeting, attendee_locale)
      timezone_details = timezone_details(meeting, owner_timezone, attendee_timezone)
      participant_details = participant_details(meeting, organizer_profile)
      url_details = url_details(meeting, organizer_profile)
      reminder_details = reminder_details(meeting, reminder_interval)

      base_details
      |> Map.merge(timezone_details)
      |> Map.merge(participant_details)
      |> Map.merge(url_details)
      |> Map.merge(reminder_details)
      |> Map.put(:attendee_locale, attendee_locale)
      |> Map.put(:address_form, address_form)
      |> Map.put(:organizer_locale, organizer_locale)
      |> Map.put(:organizer_time_format, organizer_time_format(meeting, organizer_locale))
      |> Map.put(:booking_payment, booking_payment_for(meeting))
      # Only the host's emails name it (`TemplateHelper.organizer_meeting_details/1`):
      # which of their pages a booking came through is the host's business.
      |> Map.put(:booking_page_name, BookedThrough.name(meeting))
    end)
  end

  # A group meeting's payments belong to its seats, so `build/2` finds none
  # for the meeting: a participant's details carry their own seat's payment
  # (nil for a free seat), and the organiser's seat email, built from the
  # same recipient, carries it too. A package's payment is linked to its first
  # date but paid for all of them, so no email about one date carries it.
  defp with_seat_payment(details, %Recipient{kind: :participant, package: nil, participant_id: id}),
       do: Map.put(details, :booking_payment, BookingPayments.payment_for_participant(id))

  defp with_seat_payment(details, _recipient), do: details

  # The slot's uid is never a participant's to add, so their calendar links
  # are their seat's own, under its management token. Moving the seat gives
  # it a new token, so an older email's links add nothing after a move.
  defp with_seat_calendar(details, %Recipient{kind: :participant, management_token: token})
       when is_binary(token) do
    Map.merge(details, %{
      calendar_ics_url: Recipient.seat_calendar_url(token),
      google_calendar_url: Recipient.seat_google_calendar_url(token)
    })
  end

  defp with_seat_calendar(details, _recipient), do: details

  defp with_package_url(details, _meeting, %Recipient{package: nil}), do: details

  defp with_package_url(details, meeting, %Recipient{package: package}),
    do:
      Map.put(details, :package_url, MeetingLinks.series_url(package, organizer_profile(meeting)))

  # The organiser's chosen clock, resolved once per payload rather than per
  # template. Deliberately namespaced away from the plain `:time_format` key the
  # hero and text bodies read, so an attendee-addressed branch cannot pick it up
  # by accident: only the organiser branches copy it across.
  defp organizer_time_format(meeting, organizer_locale),
    do: HostClock.time_format(meeting, organizer_locale)

  # Look up the booking payment row attached to this meeting, if any.
  # Free bookings have no booking_payment row, so this returns nil and the
  # email template short-circuits the receipt block.
  #
  # A session of a paid series shares one payment with every other session,
  # so its amounts are the series', not the session's: while any session
  # still goes ahead, a per-session email shows no receipt, payout or
  # outstanding balance (which share of it has been refunded is not
  # recorded per session). Once none goes ahead, what is left is owed back
  # as for any released booking.
  defp booking_payment_for(%{id: meeting_id}) when is_binary(meeting_id) do
    case BookingPayments.payment_for_meeting(meeting_id) do
      %{series_id: series_id} = payment when is_binary(series_id) ->
        if BookingPayments.series_released?(payment), do: payment

      payment ->
        payment
    end
  end

  defp booking_payment_for(_meeting), do: nil

  defp owner_timezone(%{organizer_user_id: nil} = meeting) do
    Logger.error("Missing organizer_user_id for meeting, using default timezone",
      meeting_id: meeting.id
    )

    HostClock.timezone(meeting)
  end

  defp owner_timezone(meeting), do: HostClock.timezone(meeting)

  # A group meeting's row never carries an attendee: its people are its
  # participants, whose own timezone comes in through the recipient overlay.
  # A payload built from the bare slot (the organiser's copy) has no attendee
  # timezone by design, so falling back to the organiser's is not a defect.
  defp attendee_timezone(%MeetingSchema{attendee_timezone: nil} = meeting, owner_timezone)
       when meeting.capacity > 1,
       do: owner_timezone

  defp attendee_timezone(meeting, owner_timezone) do
    case meeting.attendee_timezone do
      nil ->
        Logger.warning(
          "Missing attendee_timezone for meeting, using organizer timezone as emergency fallback",
          meeting_id: meeting.id
        )

        owner_timezone

      timezone ->
        timezone
    end
  end

  # `uid` here is the calendar event's UID (the `.ics` UID and the attachment
  # filename), so it is the `calendar_uid` of the meeting as this recipient
  # sees it: a solo attendee's copy matches the organiser's event, while a
  # group participant's overlay (`Tymeslot.Meetings.Recipient`) carries their
  # seat's own UID, since each seat is its own calendar entry. The booking's
  # own `uid` is the capability behind the cancel and reschedule links, which
  # travel as their own fields.
  #
  # The title is the attendee's: this payload is built in their locale, and
  # the attendee and guest copies carry it into the `.ics` they import. The
  # organiser's copies do not render it.
  #
  # The meeting type, description, location and questions are the attendee's
  # copies when the booking carries them in this locale (`AttendeeTexts`);
  # `:original_texts` keeps the organiser's for their copies.
  defp base_details(meeting, attendee_locale) do
    attendee_meeting = AttendeeView.build(meeting, attendee_locale)
    title = attendee_meeting.title

    %{
      uid: meeting.calendar_uid,
      title: title,
      organizer_user_id: Map.get(meeting, :organizer_user_id),
      # Whose colour the email is drawn in (`Tymeslot.Emails.HostAccent`).
      booking_page_id: Map.get(meeting, :booking_page_id),
      summary: if(meeting.summary in [nil, meeting.title], do: title, else: meeting.summary),
      start_time: meeting.start_time,
      end_time: meeting.end_time,
      date: DateTime.to_date(meeting.start_time),
      duration: meeting.duration,
      location_type: determine_location_type(meeting),
      # Above 1 for a group meeting, whose participants' emails say they hold
      # one of these spots (`Tymeslot.Emails.Shared.GroupSession`).
      capacity: Map.get(meeting, :capacity),
      ical_sequence: Map.get(meeting, :ical_sequence) || 0,
      custom_field_answers: Map.get(meeting, :custom_field_answers) || %{}
    }
    |> Map.merge(snapshot_texts(attendee_meeting))
    |> put_original_texts(meeting, attendee_meeting)
    |> Sender.copy_from(meeting)
  end

  defp snapshot_texts(meeting) do
    %{
      description: meeting.description || "",
      location: format_location(meeting),
      location_details: format_location_details(meeting),
      meeting_type: meeting.meeting_type,
      custom_fields_snapshot: Map.get(meeting, :custom_fields_snapshot) || []
    }
  end

  defp put_original_texts(details, meeting, meeting), do: details

  # The organiser's copies also take back the stored title, which names the
  # meeting type in the organiser's own wording.
  defp put_original_texts(details, meeting, _attendee_meeting) do
    original =
      meeting
      |> snapshot_texts()
      |> Map.merge(%{title: meeting.title, summary: meeting.summary || meeting.title})

    Map.put(details, :original_texts, original)
  end

  defp determine_location_type(meeting), do: BookingRequestLocation.type(meeting)

  defp timezone_details(meeting, owner_timezone, attendee_timezone) do
    %{
      attendee_timezone: attendee_timezone,
      start_time_owner_tz: DateTimeUtils.convert_to_timezone(meeting.start_time, owner_timezone),
      end_time_owner_tz: DateTimeUtils.convert_to_timezone(meeting.end_time, owner_timezone),
      start_time_attendee_tz:
        DateTimeUtils.convert_to_timezone(meeting.start_time, attendee_timezone),
      end_time_attendee_tz: DateTimeUtils.convert_to_timezone(meeting.end_time, attendee_timezone)
    }
  end

  defp participant_details(meeting, organizer_profile) do
    %{
      # Organizer details
      organizer_name: meeting.organizer_name,
      organizer_email: meeting.organizer_email,
      organizer_title: meeting.organizer_title,
      organizer_avatar_url: Profiles.uploaded_avatar_url(organizer_profile),
      organizer_contact_info: dgettext("emails", "Reply to this email."),

      # Attendee details
      attendee_name: meeting.attendee_name,
      attendee_email: meeting.attendee_email,
      attendee_message: meeting.attendee_message,
      organizer_note: meeting.organizer_note,
      attendee_phone: meeting.attendee_phone,
      attendee_company: meeting.attendee_company,

      # Guests booked for by number alone
      unnamed_guests: Map.get(meeting, :unnamed_guests, 0)
    }
  end

  defp url_details(meeting, organizer_profile) do
    links =
      meeting
      |> MeetingLinks.for_meeting(organizer_profile)
      |> MeetingLinks.offered_to_booker(meeting)

    calendar_urls = MeetingLinks.calendar_urls(meeting, organizer_profile)

    %{
      # nil when the meeting has no such link, or its meeting type leaves
      # changes to the host: the templates leave an action without a URL out
      # rather than linking it to nowhere.
      view_url: links.view_url,
      reschedule_url: links.reschedule_url,
      cancel_url: links.cancel_url,
      # Built at send time like the links above. The entries they serve are
      # decided at each visit, so an older email adds the meeting's current
      # time. A group seat's links are its own instead (`with_seat_calendar/2`).
      calendar_ics_url: calendar_urls.calendar_ics_url,
      google_calendar_url: calendar_urls.google_calendar_url,
      # Where the attendee can book this again, resolved at send time rather
      # than read from the meeting row: the booking page the meeting came
      # through while that page exists, a private type's own address, else the
      # host's own page.
      booking_url:
        meeting |> BookingPages.rebooking_address(organizer_profile) |> UrlBuilder.booking_url(),
      # Where an attendee or guest reports the host's page for abuse; nil while
      # reports are off. Only emails to them carry it (`ReportLine`).
      abuse_report_url: AbuseReports.report_url(organizer_profile, meeting: meeting.id),
      meeting_url: meeting.meeting_url,
      organizer_video_url: meeting.organizer_video_url,
      attendee_video_url: meeting.attendee_video_url,
      # The guests' link is the one this payload has to build rather than
      # read: it is not a column on the meeting, because a booking has any
      # number of guests. It names nobody, so one link serves them all and
      # the payload carries it once however many guests it is sent to.
      guest_video_url: VideoRoomJoinUrls.guest_join_url(meeting)
    }
  end

  defp organizer_profile(meeting), do: meeting |> Map.get(:organizer_user_id) |> profile_for()

  defp profile_for(nil), do: nil

  defp profile_for(user_id) do
    case Profiles.get_profile_by_user_id(user_id) do
      {:ok, profile} -> profile
      {:error, :not_found} -> nil
    end
  end

  defp reminder_details(meeting, reminder_interval) do
    case Reminders.normalize_reminder(reminder_interval) do
      {:ok, reminder} ->
        build_reminder_details_from_interval(reminder)

      _error ->
        meeting
        |> Map.get(:reminders)
        |> Reminders.normalize_reminders()
        |> upcoming_reminders(meeting)
    end
  end

  # Describe only the reminders that will still be sent: one whose send time
  # has already passed (a booking made two days ahead of a meeting with a
  # three-day reminder) is never scheduled, so counting it would promise the
  # attendee an email they will not get.
  defp upcoming_reminders([], meeting), do: handle_normalized_reminders([], meeting)

  defp upcoming_reminders(reminders, meeting) do
    now = DateTime.utc_now()

    case Enum.filter(reminders, &reminder_ahead?(&1, meeting.start_time, now)) do
      [] -> legacy_reminder_details(nil)
      upcoming -> handle_normalized_reminders(upcoming, meeting)
    end
  end

  defp reminder_ahead?(%{value: value, unit: unit}, start_time, now) do
    send_at = DateTime.add(start_time, -Reminders.reminder_interval_seconds(value, unit), :second)
    DateTime.after?(send_at, now)
  end

  defp build_reminder_details_from_interval(%{value: value, unit: unit}) do
    reminder_label = localized_reminder_label(value, unit)
    time_until = localized_time_until(value, unit)

    %{
      reminder_time: reminder_label,
      reminder_raw: %{value: value, unit: unit},
      default_reminder_time: reminder_label,
      time_until: time_until,
      time_until_friendly: dgettext("emails", "in %{label}", label: time_until),
      reminders_enabled: true,
      reminders_summary:
        dgettext("emails", "Reminder %{label} before the appointment.", label: reminder_label)
    }
  end

  # A meeting booked before reminders were stored as value and unit carries
  # a label instead. One that reads as an interval is localised like any
  # other, for both recipients; free text the app no longer writes is kept.
  defp handle_normalized_reminders([], meeting) do
    label = legacy_reminder_label(meeting)

    case Reminders.parse_label(label) do
      {:ok, reminder} -> handle_normalized_reminders([reminder], meeting)
      :error -> legacy_reminder_details(label)
    end
  end

  defp handle_normalized_reminders([reminder], _meeting) do
    reminder_label = localized_reminder_label(reminder.value, reminder.unit)
    time_until = localized_time_until(reminder.value, reminder.unit)

    %{
      reminder_time: reminder_label,
      reminder_raw: %{value: reminder.value, unit: reminder.unit},
      default_reminder_time: reminder_label,
      time_until: time_until,
      time_until_friendly: dgettext("emails", "in %{label}", label: time_until),
      reminders_enabled: true,
      reminders_summary:
        dgettext("emails", "I'll send you a reminder %{label} before our appointment.",
          label: reminder_label
        )
    }
  end

  defp handle_normalized_reminders(reminder_list, _meeting) do
    closest =
      Enum.min_by(reminder_list, fn %{value: value, unit: unit} ->
        Reminders.reminder_interval_seconds(value, unit)
      end)

    reminder_label = localized_reminder_label(closest.value, closest.unit)
    time_until = localized_time_until(closest.value, closest.unit)

    %{
      reminder_time: reminder_label,
      reminder_raw: %{value: closest.value, unit: closest.unit},
      default_reminder_time: reminder_label,
      time_until: time_until,
      time_until_friendly: dgettext("emails", "in %{label}", label: time_until),
      reminders_enabled: true,
      reminders_summary:
        dngettext(
          "emails",
          "You'll receive %{count} reminder before the appointment.",
          "You'll receive %{count} reminders before the appointment.",
          length(reminder_list),
          count: length(reminder_list)
        )
    }
  end

  defp legacy_reminder_details(label) do
    case label do
      nil ->
        %{
          reminder_time: nil,
          default_reminder_time: nil,
          time_until: nil,
          time_until_friendly: nil,
          reminders_enabled: false,
          reminders_summary:
            dgettext("emails", "No reminder emails are scheduled for this appointment.")
        }

      legacy_label ->
        %{
          reminder_time: legacy_label,
          default_reminder_time: legacy_label,
          time_until: legacy_label,
          time_until_friendly: dgettext("emails", "in %{label}", label: legacy_label),
          reminders_enabled: true,
          reminders_summary:
            dgettext("emails", "I'll send you a reminder %{label} before our appointment.",
              label: legacy_label
            )
        }
    end
  end

  # Derive a display location from the meeting's fields. A meeting held at a
  # named place keeps it even with a video room (`Meetings.MeetingLocation.place/1`);
  # otherwise, when a video URL is present, the location is "Video Call".
  # When nothing is set, return nil so the rendering layer
  # (`Formatting.format_location/1`) substitutes the localised "TBD".
  # Legacy meetings persisted the English placeholder before that change —
  # treat it as nil here so they also render translated.
  defp format_location(meeting) do
    cond do
      place = MeetingLocation.place(meeting) -> place
      meeting.meeting_url -> "Video Call"
      meeting.location in [nil, ""] -> nil
      BookingRequestLocation.legacy_placeholder(meeting.location) == :to_be_determined -> nil
      true -> meeting.location
    end
  end

  defp format_location_details(meeting), do: format_location(meeting)

  defp legacy_reminder_label(meeting) do
    meeting.reminder_time || meeting.default_reminder_time
  end

  # The reminder label in the locale this payload is built in (the
  # attendee's); see `Formatting.format_reminder_label/2`.
  defp localized_reminder_label(value, unit) do
    Formatting.format_reminder_label(
      %{value: value, unit: unit},
      Gettext.get_locale(TymeslotWeb.Gettext)
    )
  end

  # The same time as it reads after "in"; see `Formatting.format_time_until/2`.
  defp localized_time_until(value, unit) do
    Formatting.format_time_until(
      %{value: value, unit: unit},
      Gettext.get_locale(TymeslotWeb.Gettext)
    )
  end
end
