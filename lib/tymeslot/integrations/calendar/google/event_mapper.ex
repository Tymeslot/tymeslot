defmodule Tymeslot.Integrations.Calendar.Google.EventMapper do
  @moduledoc """
  Maps outbound event data from internal representation to the Google Calendar
  API event format. Pure data transformations with no side effects.
  """

  alias Tymeslot.Integrations.Calendar.Attendee
  alias Tymeslot.Integrations.Calendar.EventColour
  alias Tymeslot.Integrations.Calendar.EventTimeFormatter
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Properties
  alias Tymeslot.Integrations.Calendar.Recurrence.RRule
  alias Tymeslot.Integrations.Calendar.Reminder
  alias Tymeslot.Utils.UrlBuilder

  # Google's attendee `responseStatus` vocabulary, keyed by the canonical reply
  # `Attendee.normalise/1` reads every cached spelling into. That read folds
  # anything unrecognised to `:needs_action`, so Google is never sent a
  # `responseStatus` it would reject.
  @google_response_statuses %{
    accepted: "accepted",
    declined: "declined",
    tentative: "tentative",
    needs_action: "needsAction"
  }

  # Event fields an edit's body carries over from the stored event because
  # `format_event_data/1` never writes them. Attachments are not among them:
  # Google only accepts them alongside `supportsAttachments=true`.
  @unmodelled_fields ~w(extendedProperties source guestsCanInviteOthers guestsCanModify
                        guestsCanSeeOtherGuests anyoneCanAddSelf)

  @doc """
  Formats internal event data into a Google Calendar API event body.

  Extracts relevant fields, adds a Google event ID when a `:uid` is present,
  and strips nil values from the result.
  """
  @spec format_event_data(map()) :: map()
  def format_event_data(event_data) do
    event_data
    |> extract_event_fields()
    |> add_google_event_id(event_data)
    |> maybe_add_conference_data(event_data)
    |> maybe_add_reminders(event_data)
    |> maybe_add_recurrence(event_data)
    |> maybe_add_colour(event_data)
    |> remove_nil_values()
  end

  @doc """
  Formats the body of a new event: `format_event_data/1`, with a series'
  excluded occurrences (`:recurrence_exceptions`) written as an `EXDATE` line
  after its rule, which Google takes in the same `recurrence` list.

  Only a new event carries them. An existing series keeps its exclusions as
  cancelled instances of its own, which an edit's body must not restate.
  """
  @spec format_new_event_data(map()) :: map()
  def format_new_event_data(event_data) do
    body = format_event_data(event_data)

    case {body["recurrence"], Properties.build_exdate(event_data)} do
      {[_rule | _rest] = recurrence, exdate} when is_binary(exdate) ->
        Map.put(body, "recurrence", recurrence ++ [exdate])

      _no_exclusions ->
        body
    end
  end

  @doc """
  Returns `true` when the event data carries a Google `conferenceData` payload,
  or asks for the conference to be removed, either of which requires the
  `conferenceDataVersion=1` query parameter on writes.
  """
  @spec requires_conference_data_version?(map()) :: boolean()
  def requires_conference_data_version?(event_data) when is_map(event_data) do
    case get_field_value(event_data, :conference_data) do
      data when is_map(data) and map_size(data) > 0 -> true
      # Taking the conference off (`ConferenceData.remove/0`) is itself a
      # conference change, which Google ignores at version 0.
      :remove -> true
      _other -> false
    end
  end

  def requires_conference_data_version?(_other), do: false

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
  Adds Tymeslot provenance markers to a Google Calendar event body.

  Sets `source` and `extendedProperties.private.createdBy` so events created
  by Tymeslot can be identified later during sync. Other properties already
  in the body's `extendedProperties` are kept.
  """
  @spec add_tymeslot_fingerprint(map()) :: map()
  def add_tymeslot_fingerprint(body) do
    properties = body["extendedProperties"] || %{}
    private = Map.put(properties["private"] || %{}, "createdBy", "tymeslot")

    # The instance that created the event, not the hosted service, so a
    # self-hoster's attendees are pointed at their own site.
    Map.merge(body, %{
      "source" => %{"title" => "Tymeslot", "url" => UrlBuilder.base_url()},
      "extendedProperties" => Map.put(properties, "private", private)
    })
  end

  @doc """
  Copies onto `body` the fields of the event as Google last gave it
  (`event_data[:provider_metadata]`, the cached raw event) that Tymeslot does
  not model. `events.update` is a `PUT`, so a field left out of its body is
  reset: other apps' `extendedProperties` would be deleted and the guest
  permissions returned to Google's defaults on every edit.
  """
  @spec carry_unmodelled_fields(map(), map()) :: map()
  def carry_unmodelled_fields(body, %{provider_metadata: %{} = stored}),
    do: Map.merge(Map.take(stored, @unmodelled_fields), body)

  def carry_unmodelled_fields(body, _event_data), do: body

  # A recurring instance's id is its series id plus the original start,
  # `<id>_YYYYMMDD` or `<id>_YYYYMMDDTHHMMSSZ`. It is already a Google id, and
  # it is case-sensitive, so it must reach the API exactly as Google sent it.
  @instance_id ~r/\A[a-v0-9]{5,1024}_\d{8}(T\d{6}Z)?\z/

  @doc """
  The Google event id an event of Tymeslot's own is created under, derived from
  its UID. Not for an id read from Google, which goes back as it came: ids of
  other forms, such as those of imported events, would be hashed into the id of
  no event.

  Google iCalUIDs have the format `{event_id}@google.com` — the domain is
  stripped. UUIDs may contain hyphens — those are stripped too. The result
  must be 5-1024 characters of lowercase a-v and 0-9 (base32hex). When the
  input does not satisfy that constraint a SHA-256 hash is used as fallback.
  A recurring instance id (`<id>_YYYYMMDD[THHMMSSZ]`, produced by syncing
  with `singleEvents=true`) is already a valid, case-sensitive Google id and
  is passed through untouched rather than hashed.
  """
  @spec uuid_to_google_event_id(String.t()) :: String.t()
  def uuid_to_google_event_id(uid) when is_binary(uid) do
    if Regex.match?(@instance_id, uid), do: uid, else: to_google_event_id(uid)
  end

  defp to_google_event_id(uid) do
    # Strip @domain only for the base32hex fast-path check (Google's own iCalUIDs
    # use the format "{event_id}@google.com"). The full UID is always used for
    # the hash fallback so that different UIDs sharing a local-part never collide.
    base =
      uid
      |> String.split("@")
      |> hd()
      |> String.replace("-", "")
      |> String.downcase()

    if String.match?(base, ~r/^[a-v0-9]{5,1024}$/) do
      base
    else
      # Input is not a valid base32hex ID (e.g. arbitrary string UID) —
      # hash the FULL uid to produce a deterministic, valid Google event ID.
      :crypto.hash(:sha256, uid)
      |> Base.hex_encode32(case: :lower, padding: false)
      |> String.slice(0, 32)
    end
  end

  # --- Private helpers ---

  defp extract_event_fields(event_data) do
    timezone = write_timezone(event_data)

    %{
      "summary" => get_field_value(event_data, :summary),
      "description" => get_field_value(event_data, :description),
      "location" => get_field_value(event_data, :location),
      "start" =>
        EventTimeFormatter.format_with_timezone(
          get_field_value(event_data, :start_time),
          timezone
        ),
      "end" =>
        EventTimeFormatter.format_with_timezone(
          get_field_value(event_data, :end_time),
          timezone
        ),
      "status" => to_string_or_default(get_field_value(event_data, :status), "confirmed"),
      "transparency" => map_transparency(get_field_value(event_data, :transparency)),
      "visibility" => map_visibility(get_field_value(event_data, :visibility)),
      "attendees" => build_attendees(event_data)
    }
  end

  # Google refuses a recurring timed event whose start names no zone
  # ("Missing time zone definition for start time"): it steps the series in
  # one. A series written without a zone is a series in UTC, which is how its
  # instants already read, so that is the zone it is given.
  defp write_timezone(event_data) do
    case {get_field_value(event_data, :timezone), get_field_value(event_data, :recurrence_rule),
          get_field_value(event_data, :start_time)} do
      {zone, _rule, _start} when is_binary(zone) and zone != "" -> zone
      {_none, rule, %DateTime{}} when is_binary(rule) and rule != "" -> "Etc/UTC"
      {zone, _rule, _start} -> zone
    end
  end

  defp build_attendees(event_data) do
    case get_field_value(event_data, :attendees) do
      attendees when is_list(attendees) and attendees != [] ->
        Enum.map(attendees, &google_attendee/1)

      _none ->
        legacy_attendee(event_data)
    end
  end

  # `events.update` is a full replace, so an attendee sent without its
  # `responseStatus` comes back from Google as `needsAction` and every reply
  # already given to the invitation is thrown away, silently, because the
  # write suppresses notifications. The cached status is therefore carried
  # across whenever the event has one. An attendee the edit just added has
  # none, and the key is left out for them: Google's own default for a new
  # invitee is `needsAction`, which is exactly right. `Attendee.normalise/1`
  # settles the shape first, since cached attendees come back from JSONB
  # string-keyed and older rows spell the label `name`.
  defp google_attendee(attendee) do
    attendee = Attendee.normalise(attendee)

    remove_nil_values(%{
      "email" => attendee.email,
      "displayName" => attendee.display_name,
      "responseStatus" => google_response_status(attendee.response_status),
      "optional" => optional_flag(attendee.optional)
    })
  end

  defp google_response_status(nil), do: nil
  defp google_response_status(status), do: Map.fetch!(@google_response_statuses, status)

  # Google reads a missing `optional` as a required attendee, so only the
  # optional case needs writing.
  defp optional_flag(true), do: true
  defp optional_flag(false), do: nil

  # Legacy single-attendee path (ad-hoc meetings), which names the invitee on
  # the event itself rather than in an attendee list. Such an event is always
  # freshly created, so there is no response to carry.
  defp legacy_attendee(event_data) do
    case get_field_value(event_data, :attendee_email) do
      email when is_binary(email) ->
        [
          remove_nil_values(%{
            "email" => email,
            "displayName" => get_field_value(event_data, :attendee_name)
          })
        ]

      _none ->
        nil
    end
  end

  defp add_google_event_id(base_data, event_data) do
    case get_field_value(event_data, :uid) do
      nil -> base_data
      uid -> Map.put(base_data, "id", uuid_to_google_event_id(uid))
    end
  end

  defp maybe_add_conference_data(base_data, event_data) do
    case get_field_value(event_data, :conference_data) do
      data when is_map(data) and map_size(data) > 0 ->
        Map.put(base_data, "conferenceData", stringify_keys(data))

      _other ->
        base_data
    end
  end

  defp stringify_keys(map) when is_map(map) do
    Enum.into(map, %{}, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), stringify_keys(v)}
      {k, v} -> {k, stringify_keys(v)}
    end)
  end

  defp stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  defp stringify_keys(other), do: other

  # Reminders sync to Google as explicit overrides (`useDefault: false`). An
  # empty list is ambiguous: a booking or a new event that chose none, and a
  # synced event on the calendar's defaults (which the sync caches as none),
  # both carry `[]`, and both want Google's defaults, so the key is left out
  # and Google applies them (on an update's `PUT` as on a create). Only an
  # edit that takes every reminder off marks its payload `:reminders_cleared`,
  # and that is sent as an empty override list, which Google keeps as none.
  # The canonical inbound shape is `%{method: :popup | :email, minutes_before:
  # integer}`.
  defp maybe_add_reminders(base_data, event_data) do
    case get_field_value(event_data, :reminders) do
      reminders when is_list(reminders) and reminders != [] ->
        Map.put(base_data, "reminders", reminders_body(reminders))

      _none ->
        if get_field_value(event_data, :reminders_cleared) == true,
          do: Map.put(base_data, "reminders", reminders_body([])),
          else: base_data
    end
  end

  defp reminders_body(reminders),
    do: %{"useDefault" => false, "overrides" => Enum.map(reminders, &reminder_override/1)}

  # Reminder maps reach here either atom-keyed (freshly built in the create/edit
  # flow) or string-keyed (round-tripped through the JSONB cache column). Key
  # reading and provider projection are delegated to Reminder.
  defp reminder_override(reminder) do
    %{
      "method" => Reminder.google_method(Reminder.method(reminder)),
      "minutes" => Reminder.minutes_before(reminder)
    }
  end

  # Google expects `recurrence` as a list of RRULE strings, each prefixed with
  # `RRULE:`. The canonical `recurrence_rule` field may or may not already carry
  # that prefix (the Google normaliser keeps it on read; CalDAV stores it bare),
  # so any existing prefix is stripped before re-adding exactly one. Omitted
  # entirely when no rule is present.
  defp maybe_add_recurrence(base_data, event_data) do
    case get_field_value(event_data, :recurrence_rule) do
      rrule when is_binary(rrule) and rrule != "" ->
        Map.put(base_data, "recurrence", ["RRULE:#{RRule.strip_prefix(rrule)}"])

      _none ->
        base_data
    end
  end

  # The canonical `:colour` field carries a Tymeslot palette key (e.g.
  # `"tomato"`). Google events use a numeric `colorId` ("1".."11"), so the key
  # is mapped at the boundary. An unrecognised value (e.g. a raw inbound
  # colorId round-tripped from the cache) maps to nil and is omitted, leaving
  # Google's default colour untouched.
  defp maybe_add_colour(base_data, event_data) do
    case EventColour.google_color_id(get_field_value(event_data, :colour)) do
      nil -> base_data
      color_id -> Map.put(base_data, "colorId", color_id)
    end
  end

  defp to_string_or_default(nil, default), do: default
  defp to_string_or_default(value, _default) when is_binary(value), do: value
  defp to_string_or_default(value, _default) when is_atom(value), do: Atom.to_string(value)

  defp map_transparency(nil), do: nil
  defp map_transparency(:transparent), do: "transparent"
  defp map_transparency(:opaque), do: "opaque"
  defp map_transparency(value) when is_binary(value), do: value
  defp map_transparency(_other), do: nil

  defp map_visibility(nil), do: nil
  defp map_visibility(:private), do: "private"
  defp map_visibility(:public), do: "public"
  defp map_visibility(:confidential), do: "confidential"
  defp map_visibility(value) when is_binary(value), do: value
  defp map_visibility(_other), do: nil

  defp get_field_value(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, to_string(key))
    end
  end

  defp remove_nil_values(map) do
    map
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end
end
