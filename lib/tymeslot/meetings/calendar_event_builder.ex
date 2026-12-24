defmodule Tymeslot.Meetings.CalendarEventBuilder do
  @moduledoc """
  Builds calendar event data structures from meeting records.

  Transforms a meeting schema into the map format expected by calendar
  providers (CalDAV, Google, Outlook). Handles description assembly
  including attendee messages, custom question answers, and video meeting
  links.
  """

  use Gettext, backend: TymeslotWeb.Gettext
  # Writes the organiser's own calendar event, in the organiser's language.
  use TymeslotWeb.Gettext.Audience, :host

  alias Tymeslot.CustomFields.AnswerRenderer
  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.Meetings.AttendeeName
  alias Tymeslot.Meetings.GuestSchema
  alias Tymeslot.Meetings.HostManaged
  alias Tymeslot.Meetings.MeetingLocation
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.Reminders
  alias Tymeslot.Utils.MapKeys
  alias Tymeslot.Utils.UrlBuilder

  # Tymeslot's own reminder pipeline sends the reminder emails, so alarms
  # written out to a provider are always `:popup`. An EMAIL alarm would make
  # the calendar server send its own copy on top of the one Tymeslot already
  # schedules, so the attendee would be reminded twice.
  @alarm_method :popup

  @doc """
  Builds a calendar event data map from a meeting record.

  Returns a map with `:uid`, `:summary`, `:description`, `:start_time`,
  `:end_time`, `:timezone`, `:location`, `:organizer_name`,
  `:organizer_email`, `:attendee_name`, `:attendee_email`, and `:reminders`
  keys.

  The organiser fields are emitted so `ICalBuilder` can tag the resulting
  `ORGANIZER` line with `SCHEDULE-AGENT=CLIENT` (RFC 6638 §7.1) — without
  them, scheduling-aware CalDAV servers (Zimbra, Nextcloud/Sabre, Apple
  iCloud) inject their own ORGANIZER and fire the iTIP pipeline, which
  duplicates the invitation email Tymeslot already sends.

  Accepts two options, both `[]` by default, which the description lists and
  counts (`Tymeslot.Meetings.people_for_calendar/1` supplies them):

    * `:attendees`, a group meeting's participants: `%{name:, email:}`-shaped
      entries, with `:unnamed_guests` for those they bring by number alone and
      the `:participant_id` their guests carry;
    * `:guests`, those invited by email (`Tymeslot.Meetings.GuestSchema`). One
      who declined is neither listed nor counted.

  The builder is pure: it never loads the lists itself.

  The event's `:uid` is the meeting's `calendar_uid`, never its `uid`: the
  `uid` is the bearer capability behind the cancel and reschedule links, and
  anyone able to read the organiser's calendar would otherwise hold it.
  """
  @spec build_event_data(map(), keyword()) :: map()
  def build_event_data(meeting, opts \\ []) do
    # The texts go into the organiser's own calendar, in their language.
    texts =
      in_organiser_locale(meeting, fn ->
        %{
          description: describe(meeting, opts),
          location: event_location(meeting)
        }
      end)

    Map.merge(texts, %{
      uid: meeting.calendar_uid,
      summary: meeting.title,
      start_time: meeting.start_time,
      end_time: meeting.end_time,
      timezone: meeting.attendee_timezone,
      conference_url: meeting.meeting_url,
      transparency: if(Map.get(meeting, :show_as_free), do: :transparent, else: :opaque),
      status: event_status(meeting),
      attachments: build_attachments(meeting),
      organizer_name: meeting.organizer_name,
      organizer_email: meeting.organizer_email,
      # No name where it would only repeat the address (a meeting the host
      # manages names its first guest by their address), so the attendee
      # shows once, under the address.
      attendee_name: AttendeeName.display_name(meeting),
      attendee_email: meeting.attendee_email,
      reminders: build_reminders(meeting)
    })
  end

  # A named place wins over a video room, as in the emails; the room's link
  # is in the description and `conference_url`.
  defp event_location(meeting) do
    if MeetingLocation.place(meeting),
      do: organiser_location(meeting),
      else: meeting.meeting_url || organiser_location(meeting)
  end

  # A default location label ("In person") in the organiser's language, as
  # the rest of their calendar entry; a venue or their own text as written.
  defp organiser_location(meeting),
    do: MeetingTypes.display_location(meeting.location, Map.get(meeting, :location_kind))

  # A booking held for the host's manual approval is written to their calendar
  # as TENTATIVE: the slot has to be visibly taken, or the availability grid —
  # which reads provider events, not the meetings table — would keep offering
  # it to the next visitor. `CalendarEvent.blocking?/1` treats tentative as
  # blocking for exactly this reason, and `mix calendar_audit`'s tentative
  # scenario pins that against every live provider. Approval rewrites the
  # event as CONFIRMED; declining deletes it.
  #
  # Note for Outlook: Graph has no event status independent of free/busy, so a
  # `show_as_free` meeting resolves to "free" there and can never also read as
  # tentative. That is a provider limit, not something to work around here.
  defp event_status(meeting) do
    if MeetingState.awaiting_approval?(meeting), do: :tentative, else: :confirmed
  end

  # The meeting stores the reminders chosen at booking time as `%{value:,
  # unit:}` (e.g. 30 "minutes" before). The provider adapters — `ICalBuilder`'s
  # VALARM writer, Google's `EventMapper`, Outlook's Graph mapping — all
  # consume `Tymeslot.Integrations.Calendar.Reminder`'s canonical
  # `%{method:, minutes_before:}` shape instead, so the two are reconciled
  # here. Reminders round-tripped through a JSONB column come back
  # string-keyed; `Reminders.normalize_reminder/1` accepts either form and
  # rejects anything it can't read, which is dropped rather than written out
  # as a malformed alarm.
  defp build_reminders(meeting) do
    meeting
    |> Map.get(:reminders)
    |> List.wrap()
    |> Enum.flat_map(&to_alarm/1)
  end

  defp to_alarm(reminder) do
    case Reminders.normalize_reminder(reminder) do
      {:ok, %{value: value, unit: unit}} ->
        minutes_before = div(Reminders.reminder_interval_seconds(value, unit), 60)
        [%{method: @alarm_method, minutes_before: minutes_before}]

      {:error, :invalid_reminder} ->
        []
    end
  end

  @doc """
  Assembles a calendar event description from a meeting's fields.

  The attendee identity is prepended because no provider renders it the same
  way: Google shows a real attendee list, CalDAV usually does too, Zimbra
  gets only a `CONTACT` line, which most clients ignore (see
  `CalDAV.Scheduling`), and Outlook and Exchange get no attendee at all,
  since their server would mail the guest an invitation of its own. The description is the one field every client shows,
  so the organiser can always see who the meeting is with from inside their
  calendar app.

  Custom question answers are appended directly after the attendee message
  so the organiser sees what was asked at booking time alongside the rest
  of the attendee's input, without having to open the email or dashboard.

  Takes the same options as `build_event_data/2`.
  """
  @spec build_event_description(map(), keyword()) :: String.t()
  def build_event_description(meeting, opts \\ []) do
    # Rendered in the organiser's language: this entry goes into their own
    # calendar. The attendee's copy is a separate document, built by
    # `ICSGenerator` in the attendee's language. Nothing sets a Gettext locale
    # on the way here — calendar writes run from an Oban worker — so without
    # this wrapper every label below falls back to the default locale, which
    # is how a German host ends up with an "Attendee:" line.
    in_organiser_locale(meeting, fn -> describe(meeting, opts) end)
  end

  defp in_organiser_locale(meeting, fun),
    do: RecipientLocale.with_user_id_locale(Map.get(meeting, :organizer_user_id), fun)

  defp describe(meeting, opts) do
    parts = [
      attendee_identity_line(
        meeting,
        Keyword.get(opts, :attendees, []),
        opts |> Keyword.get(:guests, []) |> Enum.filter(&Seats.holds_seat?/1)
      ),
      meeting.description,
      organizer_note_section(meeting),
      attendee_message_section(meeting),
      custom_answers_section(meeting),
      attachments_section(meeting),
      video_meeting_section(meeting)
    ]

    parts
    |> Enum.filter(& &1)
    |> Enum.join()
  end

  @doc """
  Builds the canonical attachment list (`%{filename, url, content_type}`) from a
  meeting's `attachments_snapshot`. Absolute download URLs are derived from the
  endpoint host so calendar clients can fetch the files.
  """
  @spec build_attachments(map()) :: [map()]
  def build_attachments(meeting) do
    meeting
    |> Map.get(:attachments_snapshot)
    |> List.wrap()
    |> Enum.map(fn a ->
      %{
        filename: MapKeys.get(a, :filename),
        url: attachment_url(MapKeys.get(a, :stored_path)),
        content_type: MapKeys.get(a, :content_type)
      }
    end)
    |> Enum.reject(&is_nil(&1.url))
  end

  defp attachment_url(nil), do: nil
  defp attachment_url(path), do: UrlBuilder.build_url("/uploads/" <> path)

  # A plain-text "Attachments" block of download links. This is the universal
  # fallback that renders in every calendar client and provider (CalDAV, Google
  # description, Outlook body); CalDAV additionally gets native ATTACH lines.
  defp attachments_section(meeting) do
    case build_attachments(meeting) do
      [] ->
        nil

      attachments ->
        links = Enum.map_join(attachments, "\n", &"#{&1.filename}: #{&1.url}")
        "\n\n" <> dgettext("emails_host", "Attachments:") <> "\n#{links}"
    end
  end

  defp custom_answers_section(meeting) do
    case AnswerRenderer.labelled_answers(meeting) do
      [] ->
        nil

      answers ->
        lines = Enum.map_join(answers, "\n", fn {label, answer} -> "#{label}: #{answer}" end)
        "\n\n" <> dgettext("emails_host", "Additional details:") <> "\n" <> lines
    end
  end

  # A group meeting's people are its participants, passed in through the
  # `:attendees` option so the organiser can see who is booked from inside
  # their calendar app; its own `attendee_*` fields are always empty. A solo
  # meeting passes no list and is described by its `attendee_*` fields. The
  # description is rebuilt on every "update" sync, so as long as the caller
  # re-fetches the lists, seat changes keep it current.
  defp attendee_identity_line(_meeting, attendees, guests) when attendees != [] do
    by_booker = Enum.group_by(guests, & &1.participant_id)

    dgettext("emails_host", "Attendees (%{count}):", count: Seats.seats_taken(attendees, guests)) <>
      "\n" <>
      Enum.map_join(attendees, "\n", fn attendee ->
        brought = Map.get(by_booker, Map.get(attendee, :participant_id), [])

        identity(Map.get(attendee, :name), attendee.email) <>
          people_suffix(Seats.seats_taken([attendee], brought)) <> guest_lines(brought)
      end) <> "\n\n"
  end

  # The provider may put this entry in the attendee's own calendar too (Google
  # does), so it gives the address only of guests they brought themselves:
  # those the host invited are counted.
  defp attendee_identity_line(%{attendee_email: email} = meeting, _attendees, guests)
       when is_binary(email) and email != "" do
    attendee =
      identity(AttendeeName.display_name(meeting), email) <>
        people_suffix(solo_people(meeting, guests))

    brought = Enum.filter(guests, &(GuestSchema.inviter(&1) == :booker))

    dgettext("emails_host", "Attendee: %{attendee}", attendee: attendee) <>
      guest_lines(brought) <> "\n\n"
  end

  defp attendee_identity_line(_meeting, _attendees, _guests), do: nil

  # The attendee of a meeting the host manages is one of its guests.
  defp solo_people(meeting, guests) do
    if HostManaged.managed?(meeting) and guests != [],
      do: Seats.seats_taken([], guests),
      else: Seats.seats_taken([meeting], guests)
  end

  defp identity(name, email) when is_binary(name) and name != "", do: "#{name} <#{email}>"
  defp identity(_no_name, email), do: email

  defp guest_lines(guests),
    do: Enum.map_join(guests, &"\n  + #{identity(Map.get(&1, :name), &1.email)}")

  # A booker stands for everyone they bring.
  defp people_suffix(1), do: ""

  defp people_suffix(people),
    do: " " <> dngettext("emails_host", "(%{count} person)", "(%{count} people)", people)

  # `Map.get/2`: the builder is also handed plain maps that predate the field.
  defp organizer_note_section(meeting) do
    case Map.get(meeting, :organizer_note) do
      note when is_binary(note) and note != "" ->
        "\n\n" <>
          dgettext("emails_host", "Message from %{name}:", name: meeting.organizer_name) <>
          "\n#{note}"

      _none ->
        nil
    end
  end

  defp attendee_message_section(meeting) do
    case meeting.attendee_message do
      nil -> nil
      message -> "\n\n" <> dgettext("emails_host", "Message from attendee:") <> "\n#{message}"
    end
  end

  defp video_meeting_section(meeting) do
    case meeting.meeting_url do
      nil -> nil
      url -> "\n\n" <> dgettext("emails_host", "Video meeting:") <> " #{url}"
    end
  end
end
