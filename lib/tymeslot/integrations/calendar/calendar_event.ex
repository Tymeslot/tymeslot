defmodule Tymeslot.Integrations.Calendar.CalendarEvent do
  @moduledoc """
  Canonical representation of a calendar event from any external provider.

  Every event in the cache is an instance of this struct. Providers produce
  these via `new/1` or `new!/1` during normalisation — validation happens at
  construction time so downstream code can trust the shape.

  `former_uids` is not cached: it names uids the event's row may still be cached
  under, for the write that caches the event (`FormerUidQueries`), each with
  what the row then holds (`t:held/0`).
  """

  @typedoc """
  What tells the row of an event from that of another date cached under the same
  uid: the start its series was read with, or its own, a date for an all-day
  event. `nil` when no row under the uid of another event can be the event's.
  """
  @type held :: {:series_start, DateTime.t()} | {:start, DateTime.t() | Date.t()} | nil

  @type t :: %__MODULE__{
          uid: String.t(),
          calendar_integration_id: integer(),
          provider: :google | :outlook | :caldav | :ics_url | :exchange | :debug,
          provider_calendar_id: String.t(),
          provider_event_id: String.t() | nil,
          recurring_event_id: String.t() | nil,
          summary: String.t() | nil,
          description: String.t() | nil,
          location: String.t() | nil,
          visibility: :public | :private | :confidential | nil,
          colour: String.t() | nil,
          all_day: boolean(),
          start_date: Date.t() | nil,
          end_date: Date.t() | nil,
          start_at: DateTime.t() | nil,
          end_at: DateTime.t() | nil,
          timezone: String.t() | nil,
          transparency: :transparent | :opaque,
          status: :confirmed | :tentative | :cancelled | :declined,
          organiser: map() | nil,
          attendees: [map()],
          recurrence_rule: String.t() | nil,
          recurrence_exceptions: [Date.t()],
          recurrence_id: String.t() | nil,
          recurrence_id_range: :this_and_future | nil,
          attachments: [map()],
          links: [map()],
          reminders: [map()],
          etag: String.t() | nil,
          synced_at: DateTime.t(),
          provider_updated_at: DateTime.t() | nil,
          provider_metadata: map(),
          raw_ical: String.t() | nil,
          created_by_tymeslot: boolean(),
          former_uids: [{String.t(), held()}]
        }

  @enforce_keys [
    :uid,
    :calendar_integration_id,
    :provider,
    :provider_calendar_id,
    :all_day,
    :synced_at
  ]

  defstruct [
    :uid,
    :calendar_integration_id,
    :provider,
    :provider_calendar_id,
    :provider_event_id,
    :recurring_event_id,
    :summary,
    :description,
    :location,
    :visibility,
    :colour,
    :all_day,
    :start_date,
    :end_date,
    :start_at,
    :end_at,
    :timezone,
    :organiser,
    :recurrence_rule,
    :recurrence_id,
    :recurrence_id_range,
    :etag,
    :synced_at,
    :provider_updated_at,
    :raw_ical,
    transparency: :opaque,
    status: :confirmed,
    attendees: [],
    recurrence_exceptions: [],
    attachments: [],
    links: [],
    reminders: [],
    provider_metadata: %{},
    created_by_tymeslot: false,
    former_uids: []
  ]

  @spec new(map()) :: {:ok, t()} | {:error, String.t()}
  def new(attrs) when is_map(attrs) do
    with :ok <- validate_uid(attrs),
         :ok <- validate_required(attrs),
         :ok <- validate_provider_event_id(attrs),
         :ok <- validate_timing(attrs) do
      {:ok, struct!(__MODULE__, apply_defaults(attrs))}
    end
  end

  @spec new!(map()) :: t()
  def new!(attrs) do
    case new(attrs) do
      {:ok, event} -> event
      {:error, reason} -> raise ArgumentError, "invalid CalendarEvent: #{reason}"
    end
  end

  @doc """
  Returns `true` if this event blocks availability.

  An event blocks when it is opaque (not free/transparent), has not been
  cancelled or declined, and takes up time: a timed event that ends at the
  instant it starts marks a moment, as RFC 5545 §3.6.1 reads a DATE-TIME
  DTSTART with no DTEND, and leaves the time around it free.
  """
  @spec blocking?(t() | map()) :: boolean()
  def blocking?(%__MODULE__{status: status}) when status in [:cancelled, :declined], do: false
  def blocking?(%__MODULE__{transparency: :transparent}), do: false

  def blocking?(%__MODULE__{all_day: false} = event),
    do: not instant?(event.start_at, event.end_at)

  def blocking?(%__MODULE__{}), do: true
  # Plain maps from the fresh-fetch path carry string-valued fields: lowercase
  # from the OAuth providers' `convert_events`, the property's own value
  # (`STATUS:CANCELLED`) from the CalDAV family's, which passes the parsed
  # event through as it is.
  def blocking?(%{} = event) do
    not unavailable_status?(event[:status]) and event[:transparency] != "transparent" and
      not instant?(event[:start_time], event[:end_time])
  end

  @doc """
  The live-read `events` (plain maps) with the copies of one event, which
  share a uid and a start, reduced to one. A copy that blocks is kept over one
  that does not: the host may have declined a meeting on one calendar and
  accepted it on another, and the time is busy. Of those alike in that, the
  one that ends last is kept: a copy may have been lengthened, or missed the
  organiser's change, and the time is busy while any of them runs.

  `compared_as` gives the form an event is compared in, for events whose end
  is not yet the time they run to.
  """
  @spec unique_copies([map()], (map() -> map())) :: [map()]
  def unique_copies(events, compared_as \\ &Function.identity/1) do
    events
    |> Enum.sort_by(
      fn event ->
        event = compared_as.(event)
        {blocking?(event), last_second(event)}
      end,
      :desc
    )
    |> Enum.uniq_by(&{&1[:uid], &1[:start_time]})
  end

  # Copies share their start, so an all-day event's dates, which begin when its
  # owner's day does, are only ever compared with each other.
  defp last_second(event) do
    case event[:end_time] || event[:start_time] do
      %DateTime{} = last -> DateTime.to_unix(last)
      %Date{} = last -> Date.to_gregorian_days(last) * 86_400
      _unknown -> 0
    end
  end

  @doc """
  Whether the event overlaps `{range_start, range_end}`, by the rule
  `ProviderCalendarEventQueries.where_overlapping_range/3` reads the cache
  with, so an event kept by one is found by the other.
  """
  @spec overlaps?(t(), {DateTime.t(), DateTime.t()}) :: boolean()
  def overlaps?(%__MODULE__{all_day: true} = event, {range_start, range_end}) do
    Date.compare(event.start_date, DateTime.to_date(range_end)) != :gt and
      Date.compare(event.end_date, DateTime.to_date(range_start)) == :gt
  end

  def overlaps?(%__MODULE__{} = event, {range_start, range_end}) do
    DateTime.before?(event.start_at, range_end) and
      (DateTime.after?(event.end_at, range_start) or
         not DateTime.before?(event.start_at, range_start))
  end

  defp unavailable_status?(status) when is_binary(status),
    do: String.downcase(String.trim(status)) in ["cancelled", "declined"]

  defp unavailable_status?(_status), do: false

  defp instant?(%DateTime{} = start, %DateTime{} = finish),
    do: DateTime.compare(start, finish) == :eq

  defp instant?(_start, _finish), do: false

  @doc """
  Returns the event marked busy whatever its feed said, as a subscription set
  to count every event as busy (`all_events_busy`) hands it out. A cancelled or
  declined event still does not block.
  """
  @spec as_busy(t() | map()) :: t() | map()
  def as_busy(%__MODULE__{} = event), do: %{event | transparency: :opaque}
  def as_busy(%{} = event), do: Map.put(event, :transparency, "opaque")

  # --- Validation helpers ---

  defp validate_uid(%{uid: uid}) when is_binary(uid) and byte_size(uid) > 0, do: :ok
  defp validate_uid(%{uid: _uid}), do: {:error, "uid must be a non-empty string"}
  defp validate_uid(_attrs), do: {:error, "uid is required"}

  @required_fields [:calendar_integration_id, :provider, :provider_calendar_id, :synced_at]

  defp validate_required(attrs) do
    missing = Enum.filter(@required_fields, &(not Map.has_key?(attrs, &1)))

    case missing do
      [] -> :ok
      keys -> {:error, "missing required fields: #{inspect(keys)}"}
    end
  end

  defp validate_provider_event_id(%{provider: provider} = attrs)
       when provider in [:google, :outlook] do
    id = Map.get(attrs, :provider_event_id)

    if is_binary(id) and byte_size(id) > 0 do
      :ok
    else
      {:error, "provider_event_id is required for #{provider} events"}
    end
  end

  defp validate_provider_event_id(_attrs), do: :ok

  # The timing fields are asserted by struct type, not merely by presence. The
  # storage columns are typed (`:date` for the all-day pair, `:utc_datetime_usec`
  # for the timed pair), so a `%DateTime{}` sitting in `end_date` (which an iCal
  # feed mixing `VALUE=DATE` and `DATE-TIME` in one VEVENT produces) is rejected
  # here rather than failing the whole batch insert further down. Each provider
  # already skips events this refuses, so one malformed event costs that event
  # instead of the entire calendar's sync.
  defp validate_timing(%{all_day: true, start_date: %Date{}, end_date: %Date{}} = attrs) do
    if attrs[:start_at] != nil or attrs[:end_at] != nil do
      {:error, "all-day events must not have start_at or end_at"}
    else
      :ok
    end
  end

  defp validate_timing(%{all_day: true}),
    do: {:error, "all-day events require Date values for start_date and end_date"}

  defp validate_timing(%{all_day: false, start_at: %DateTime{}, end_at: %DateTime{}} = attrs) do
    if attrs[:start_date] != nil or attrs[:end_date] != nil do
      {:error, "timed events must not have start_date or end_date"}
    else
      :ok
    end
  end

  defp validate_timing(%{all_day: false}),
    do: {:error, "timed events require DateTime values for start_at and end_at"}

  defp validate_timing(_attrs), do: {:error, "all_day is required"}

  defp apply_defaults(attrs) do
    attrs
    |> Map.put_new(:transparency, :opaque)
    |> Map.put_new(:status, :confirmed)
    |> Map.put_new(:attendees, [])
    |> Map.put_new(:recurrence_exceptions, [])
    |> Map.put_new(:attachments, [])
    |> Map.put_new(:links, [])
    |> Map.put_new(:reminders, [])
    |> Map.put_new(:provider_metadata, %{})
    |> Map.put_new(:created_by_tymeslot, false)
  end
end
