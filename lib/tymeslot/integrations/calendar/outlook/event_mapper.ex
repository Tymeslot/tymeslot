defmodule Tymeslot.Integrations.Calendar.Outlook.EventMapper do
  @moduledoc """
  Maps outbound event data from Tymeslot's internal format to
  Microsoft Graph API format for Outlook Calendar operations.
  """

  alias Tymeslot.Integrations.Calendar.Attendee
  alias Tymeslot.Integrations.Calendar.EventTimeFormatter
  alias Tymeslot.Integrations.Calendar.Outlook.RecurrenceConverter
  alias Tymeslot.Integrations.Calendar.Outlook.TymeslotFingerprint
  alias Tymeslot.Integrations.Calendar.Reminder
  alias Tymeslot.Integrations.Shared.GraphTransactionId
  alias Tymeslot.Timezones.WindowsZones

  # Graph's `showAs` states that block time, besides plain `busy`.
  @blocking_show_as ~w(tentative oof workingElsewhere)

  @doc """
  Converts Tymeslot event data into the Microsoft Graph event format.

  A repeat rule Graph has no pattern for, or one Graph would write with
  other dates (`{:error, :day_missing_in_some_months}`), is refused rather
  than written as another (see `Outlook.RecurrenceConverter`).

  `:online_meeting`, the Graph fields of a Teams meeting the event is to
  carry (`MeetingProvisioning.booking_event_video_fields/1`), are written as
  they are; event data without it leaves the event's online meeting alone.

  A booking's guest (`:attendee_email`, from
  `Tymeslot.Meetings.CalendarEventBuilder`) is not made an attendee: Graph
  mails an event's attendees on every write, with no way to turn that off, so
  the guest would get an invitation from the host's mailbox on top of
  Tymeslot's own email. The host finds them in the description instead. Only
  an `:attendees` list, the guests the host put on an event themselves, is
  sent.
  """
  @spec format_event_data(map()) ::
          {:ok, map()}
          | {:error, :rule_not_supported_by_outlook | :day_missing_in_some_months}
  def format_event_data(event_data) do
    base = %{
      "subject" => extract_field(event_data, :summary, "summary"),
      "body" => build_event_body(event_data),
      "location" => build_event_location(event_data),
      "start" => build_event_datetime(event_data, :start_time, "start_time"),
      "end" => build_event_datetime(event_data, :end_time, "end_time"),
      "showAs" => map_show_as(event_data),
      "sensitivity" => map_sensitivity(event_data),
      "attendees" => build_attendees(event_data)
    }

    base =
      if all_day_event?(event_data),
        do: Map.put(base, "isAllDay", true),
        else: base

    with {:ok, recurrence} <- recurrence(event_data) do
      {:ok,
       base
       |> add_reminder(event_data)
       |> add_online_meeting(event_data)
       |> Map.put("recurrence", recurrence)
       |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
       |> Map.new()}
    end
  end

  @doc """
  Marks `body` as Tymeslot's unless `event_data` says the event belongs to
  someone else (`created_by_tymeslot: false`, which the calendar grid sends
  for an event it did not create). Anything that does not say so is a
  booking or an event Tymeslot is creating, and is marked: a booking whose
  mark was dropped would be read back by the next sync as an external event.
  """
  @spec put_provenance(map(), map()) :: map()
  def put_provenance(body, %{created_by_tymeslot: false}), do: body
  def put_provenance(body, _event_data), do: add_tymeslot_fingerprint(body)

  @doc """
  Adds Graph's `transactionId` (`GraphTransactionId`) to the body of an event
  create whose `event_data` names it with a `:creation_key`.

  The id is derived from the key, `scope` (the integration and calendar
  written to) and the event's time. A retry of the same create sends the same
  id; a create for a meeting moved while the first answer was lost sends a new
  one, since a replay would answer with the event at its old time.

  The rest of the body is deliberately left out. A retry whose content changed
  meanwhile (a video link attached while the first answer was lost) must still
  be answered with the event already written, or Graph writes a second. The
  replayed event carries the first attempt's content until the next update
  reaches it: once its id is recorded, the meeting's create job switches to
  an update.
  Without a key the body is returned unchanged.
  """
  @spec put_transaction_id(map(), term(), map()) :: map()
  def put_transaction_id(body, scope, %{creation_key: key}) when is_binary(key) do
    timing = Map.take(body, ["start", "end", "recurrence"])
    Map.put(body, "transactionId", GraphTransactionId.derive({scope, key, timing}))
  end

  def put_transaction_id(body, _scope, _event_data), do: body

  @doc """
  Marks the body of an event create with the `:creation_key` that names it
  (`TymeslotFingerprint.creation_mark/1`), so that the event can be found if
  the answer with its id is lost. Without a key the body is returned
  unchanged.
  """
  @spec put_creation_mark(map(), map()) :: map()
  def put_creation_mark(body, %{creation_key: key}) when is_binary(key) do
    mark = %{
      "id" => TymeslotFingerprint.creation_property_id(),
      "value" => TymeslotFingerprint.creation_mark(key)
    }

    Map.update(body, "singleValueExtendedProperties", [mark], &(&1 ++ [mark]))
  end

  def put_creation_mark(body, _event_data), do: body

  @doc """
  Adds the Tymeslot fingerprint extended property to a Graph API event body,
  so that events created by Tymeslot can be identified later during sync.
  """
  @spec add_tymeslot_fingerprint(map()) :: map()
  def add_tymeslot_fingerprint(body) do
    Map.put(body, "singleValueExtendedProperties", [
      %{"id" => TymeslotFingerprint.property_id(), "value" => "tymeslot"}
    ])
  end

  # Private helpers

  defp add_online_meeting(body, %{online_meeting: %{} = fields}),
    do: Map.merge(body, Map.new(fields, fn {key, value} -> {to_string(key), value} end))

  defp add_online_meeting(body, _event_data), do: body

  # Graph's `PATCH` replaces the event's whole `attendees` collection with the
  # one it is sent, and an attendee's `status` cannot be written: Graph fills
  # it from the replies the organiser received and ignores it on a request
  # body. Every attendee in a PATCH therefore comes back with no reply, so the
  # collection is sent only when the caller supplied one, which the grid does
  # only for an edit that changes the guest list (see
  # `Tymeslot.CalendarGrid.EventEdit`). A supplied empty list is still sent,
  # because it is the removal of the last guest; a payload that says nothing
  # about attendees leaves Graph's list, and its replies, alone. A booking's
  # payload never does: an event written with its guest as an attendee keeps
  # them, since an empty list would mail them a cancellation.
  defp build_attendees(event_data) do
    case extract_field(event_data, :attendees, "attendees") do
      [_first | _rest] = attendees ->
        attendees
        |> Enum.map(&Attendee.normalise/1)
        |> Enum.map(&graph_attendee(&1.email, &1.display_name))
        |> Enum.reject(&is_nil/1)

      [] ->
        []

      _no_opinion ->
        nil
    end
  end

  defp graph_attendee(email, name) when is_binary(email) do
    %{"emailAddress" => %{"address" => email, "name" => name || email}, "type" => "required"}
  end

  defp graph_attendee(_no_email, _name), do: nil

  defp extract_field(event_data, atom_key, string_key) do
    Map.get(event_data, atom_key) || Map.get(event_data, string_key)
  end

  defp build_event_body(event_data) do
    %{
      "contentType" => "Text",
      "content" => extract_field(event_data, :description, "description") || ""
    }
  end

  defp build_event_location(event_data) do
    %{
      "displayName" => extract_field(event_data, :location, "location") || ""
    }
  end

  defp build_event_datetime(event_data, atom_key, string_key) do
    datetime = extract_field(event_data, atom_key, string_key)
    timezone = extract_field(event_data, :timezone, "timezone")

    case datetime do
      %Date{} = date ->
        # Outlook requires dateTime format even for all-day events
        %{
          "dateTime" => "#{Date.to_iso8601(date)}T00:00:00.0000000",
          "timeZone" => timezone || "UTC"
        }

      _other ->
        datetime
        |> EventTimeFormatter.format_with_timezone(timezone,
          include_when_missing?: true,
          include_timezone_on_error?: true
        )
        |> series_zone_name(event_data)
    end
  end

  # Graph accepts every Windows zone name but only some IANA ones, so a
  # series, which Graph expands in the zone it is given, is written with the
  # Windows zone that keeps its offsets. The wall clock stays the IANA zone's.
  defp series_zone_name(%{"timeZone" => zone} = value, event_data) when is_binary(zone) do
    case extract_field(event_data, :recurrence_rule, "recurrence_rule") do
      rule when is_binary(rule) and rule != "" ->
        %{value | "timeZone" => WindowsZones.from_iana(zone, series_start(event_data))}

      _one_off ->
        value
    end
  end

  defp series_zone_name(value, _event_data), do: value

  defp series_start(event_data) do
    case extract_field(event_data, :start_time, "start_time") do
      %DateTime{} = start -> start
      _other -> DateTime.utc_now()
    end
  end

  # Free is the one state that leaves the organiser bookable. Graph's other
  # blocking states are kept as `:show_as`, the state the sync last read
  # (`Tymeslot.CalendarGrid.ProviderPayload.put_show_as/3`), so an edit that
  # leaves free/busy alone does not turn an out-of-office into plain busy.
  defp map_show_as(event_data) do
    transparency = extract_field(event_data, :transparency, "transparency")
    status = extract_field(event_data, :status, "status")
    show_as = extract_field(event_data, :show_as, "show_as")

    cond do
      transparency in [:transparent, "transparent"] -> "free"
      show_as in @blocking_show_as -> show_as
      status in [:tentative, "tentative"] -> "tentative"
      true -> "busy"
    end
  end

  defp map_sensitivity(event_data) do
    case extract_field(event_data, :visibility, "visibility") do
      v when v in [:private, "private"] -> "private"
      v when v in [:confidential, "confidential"] -> "confidential"
      _other -> nil
    end
  end

  defp all_day_event?(event_data) do
    start_time = extract_field(event_data, :start_time, "start_time")
    match?(%Date{}, start_time)
  end

  # Microsoft Graph models a single lead-time reminder per event via
  # `reminderMinutesBeforeStart` + `isReminderOn` — it has no per-reminder
  # method and cannot represent multiple reminders. Only the first reminder's
  # lead time round-trips; additional reminders are dropped on the Outlook path.
  defp add_reminder(base, event_data) do
    case extract_field(event_data, :reminders, "reminders") do
      [first | _rest] when is_map(first) ->
        base
        |> Map.put("isReminderOn", true)
        |> Map.put("reminderMinutesBeforeStart", Reminder.minutes_before(first))

      _none ->
        Map.put(base, "isReminderOn", false)
    end
  end

  # Microsoft Graph requires a structured `recurrence` object (pattern + range)
  # rather than an RRULE string; the converter builds it from the canonical
  # `recurrence_rule` field. The range needs the event's start date, derived from
  # `start_time` (a Date for all-day events, otherwise a DateTime). Omitted when
  # no rule is present or the start date cannot be determined.
  defp recurrence(event_data) do
    rrule = extract_field(event_data, :recurrence_rule, "recurrence_rule")
    timezone = extract_field(event_data, :timezone, "timezone")

    with rrule when is_binary(rrule) and rrule != "" <- rrule,
         %Date{} = start_date <- recurrence_start_date(event_data, timezone) do
      RecurrenceConverter.rrule_to_outlook(rrule, start_date, timezone)
    else
      _none -> {:ok, nil}
    end
  end

  # Graph reads the range's `startDate`, and the weekday a weekly pattern
  # falls back to, in the event's own zone: 08:00 on a Monday in Tokyo is
  # Sunday in UTC.
  defp recurrence_start_date(event_data, timezone) do
    case extract_field(event_data, :start_time, "start_time") do
      %Date{} = date -> date
      %DateTime{} = dt -> dt |> local_in(timezone) |> DateTime.to_date()
      _other -> nil
    end
  end

  defp local_in(datetime, timezone) when is_binary(timezone) do
    case DateTime.shift_zone(datetime, timezone) do
      {:ok, local} -> local
      {:error, _reason} -> datetime
    end
  end

  defp local_in(datetime, _timezone), do: datetime
end
