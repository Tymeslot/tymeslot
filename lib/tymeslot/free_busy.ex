defmodule Tymeslot.FreeBusy do
  @moduledoc """
  Publishes a profile's busy intervals as an iCalendar `VFREEBUSY` feed.

  The feed is exposed at `GET /free-busy/:token`. A profile opts in by
  generating a secret token (`enable_feed/1`); clearing it (`disable_feed/1`)
  takes the feed offline. Busy intervals are derived from the same connected
  calendar events the availability engine treats as blocking, plus the
  profile's bookings and time off, so a booking counts before it has reached
  a calendar, or without one connected, and a holiday entered in Tymeslot
  rather than in a calendar is published as busy too.

  A booking stands in for its copy on a calendar, whatever became of the
  copy, as it does on the booking page (`Tymeslot.Meetings.BusyPeriods`). One
  whose meeting type shows its bookings as free on the calendar is not busy
  time here. The feed gives the times of a booking and nothing else.

  The feed also counts the blocking calendars the event cache does not hold,
  read live every few minutes at most, and says so when it cannot answer for
  one of them (`Outlook.UncachedCalendars`): a subscriber replaces what it
  holds with what it is given, so a feed without that calendar would show its
  busy time as free. `busy_intervals/3`, for the dashboard's quicker reads,
  takes the cache alone.

  An event counts as the booking page counts it
  (`Tymeslot.Availability.Bookability.busy_for_bookings?/2`), so the
  organiser's "Treat as Busy" or "Treat as Free" on an all-day event reaches
  the feed too.
  """

  alias Tymeslot.Availability.{Bookability, Events, TimeOff}
  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.AvailabilityView
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarEventQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.FreebusyGenerator
  alias Tymeslot.Integrations.Calendar.Outlook.LastReads
  alias Tymeslot.Integrations.Calendar.Outlook.UncachedCalendars
  alias Tymeslot.Integrations.Calendar.SeriesPreview
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.ProfileQueries
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Security.Token

  @token_bytes 24
  @default_horizon_days 60

  @doc "Returns the profile owning `token`, or `{:error, :not_found}`."
  @spec get_profile_by_token(String.t()) :: {:ok, ProfileSchema.t()} | {:error, :not_found}
  def get_profile_by_token(token), do: ProfileQueries.get_by_freebusy_token(token)

  @doc "Whether the profile has an active free/busy feed."
  @spec feed_enabled?(ProfileSchema.t()) :: boolean()
  def feed_enabled?(%ProfileSchema{freebusy_token: token}),
    do: is_binary(token) and token != ""

  @doc """
  Ensures the profile has a feed token, generating one if absent. Idempotent —
  an already-enabled feed keeps its existing token.
  """
  @spec enable_feed(ProfileSchema.t()) ::
          {:ok, ProfileSchema.t()} | {:error, Ecto.Changeset.t()}
  def enable_feed(%ProfileSchema{} = profile) do
    if feed_enabled?(profile) do
      {:ok, profile}
    else
      ProfileQueries.update_freebusy_token(profile, Token.generate(@token_bytes))
    end
  end

  @doc "Issues a fresh token, invalidating any previously shared feed URL."
  @spec regenerate_token(ProfileSchema.t()) ::
          {:ok, ProfileSchema.t()} | {:error, Ecto.Changeset.t()}
  def regenerate_token(%ProfileSchema{} = profile),
    do: ProfileQueries.update_freebusy_token(profile, Token.generate(@token_bytes))

  @doc """
  Disables the feed by clearing the token, and forgets what it read of the
  profile's calendars.
  """
  @spec disable_feed(ProfileSchema.t()) ::
          {:ok, ProfileSchema.t()} | {:error, Ecto.Changeset.t()}
  def disable_feed(%ProfileSchema{} = profile) do
    with {:ok, _disabled} = ok <- ProfileQueries.update_freebusy_token(profile, nil) do
      profile.user_id
      |> CalendarIntegrationQueries.list_all_for_user_encrypted()
      |> Enum.each(&UncachedCalendars.stop_publishing/1)

      ok
    end
  end

  @doc """
  Renders the `VFREEBUSY` document for the profile over a rolling window
  (`now` → `now + horizon_days`, default #{@default_horizon_days}).

  `{:error, {:retry_after, seconds}}` when the busy time of one of the
  profile's calendars is unknown for the moment.
  """
  @spec feed(ProfileSchema.t(), keyword()) ::
          {:ok, String.t()} | {:error, {:retry_after, pos_integer()}}
  def feed(%ProfileSchema{} = profile, opts \\ []) do
    horizon_days = Keyword.get(opts, :horizon_days, @default_horizon_days)
    window_start = DateTime.truncate(Keyword.get_lazy(opts, :now, &Clock.utc_now/0), :second)
    window_end = DateTime.add(window_start, horizon_days, :day)

    with {:ok, intervals} <- published_intervals(profile, window_start, window_end) do
      {:ok,
       FreebusyGenerator.generate(
         uid: "freebusy-#{profile.id}@tymeslot.com",
         window_start: window_start,
         window_end: window_end,
         organizer_email: organizer_email(profile),
         intervals: intervals
       )}
    end
  end

  @doc """
  Returns the profile's busy intervals (UTC `{start, end}` pairs) overlapping
  the window, derived from the cached connected-calendar events that block
  availability, from the profile's bookings and from its time off.

  This is the profile's own view, so it leaves out a booking hidden from them
  (one held until its guest has paid or verified their email address), which
  they would see as busy time without an explanation. The published feed
  counts it: the time is taken, and the feed explains nothing anyway.
  """
  @spec busy_intervals(ProfileSchema.t(), DateTime.t(), DateTime.t()) ::
          [FreebusyGenerator.interval()]
  def busy_intervals(%ProfileSchema{} = profile, window_start, window_end) do
    sources = sources(profile)
    cached_intervals(profile, sources, {window_start, window_end}, include_hidden: false)
  end

  defp published_intervals(profile, window_start, window_end) do
    window = {window_start, window_end}
    sources = sources(profile)

    with {:ok, uncached, superseded} <- uncached_intervals(profile, sources, window) do
      cached =
        cached_intervals(profile, sources, window, include_hidden: true, superseded: superseded)

      {:ok, uncached ++ cached}
    end
  end

  defp sources(profile) do
    %{
      integrations: CalendarIntegrationQueries.list_active_for_user(profile.user_id),
      overrides: Bookability.for_user(profile.user_id)
    }
  end

  defp cached_intervals(profile, sources, {window_start, window_end} = window, opts) do
    # This reads the event cache directly rather than through
    # `Ics.Provider.list_events/2`, so it applies a subscription's
    # `all_events_busy` itself, or a holiday that blocks bookings would be
    # published as free.
    ids = Enum.map(sources.integrations, & &1.id)
    rules = AvailabilityView.rules(sources.integrations)
    {superseded, opts} = Keyword.pop(opts, :superseded, MapSet.new())

    # A series written from the calendar is cached as one row until its next
    # sync, so its later occurrences are previewed from that row.
    {intervals, booked} =
      ids
      |> CalendarEventQueries.in_range(window, rules)
      |> Enum.concat(SeriesPreview.blocking_events(ids, window, rules))
      |> Enum.reject(&({&1.calendar_integration_id, &1.uid} in superseded))
      |> event_intervals(profile, sources, window, opts)

    intervals ++ booked ++ TimeOff.busy_intervals(profile, window_start, window_end)
  end

  # The bookings themselves come with the cached events, so that one made,
  # moved or cancelled since a calendar was read is published as it stands.
  # With the intervals come the cached events they stand in for, each by its
  # integration's id and its uid.
  defp uncached_intervals(profile, sources, window) do
    to_intervals = fn events, read_window ->
      {intervals, _booked} =
        event_intervals(events, profile, sources, read_window, include_hidden: true)

      intervals
    end

    asking_until = UncachedCalendars.asking_until()

    Enum.reduce_while(sources.integrations, {:ok, [], MapSet.new()}, fn
      integration, {:ok, intervals, superseded} ->
        case UncachedCalendars.busy_times(integration, window, asking_until, to_intervals) do
          {:ok, busy} ->
            uids = MapSet.new(busy.superseded, &{integration.id, &1})
            {:cont, {:ok, busy.times ++ intervals, MapSet.union(superseded, uids)}}

          {:error, :unread} ->
            {:halt, {:error, {:retry_after, LastReads.ask_again_after()}}}
        end
    end)
  end

  # The intervals of the events that are busy time, without the copies of
  # bookings, and those of the bookings.
  defp event_intervals(events, profile, sources, {window_start, window_end}, opts) do
    by_id = Map.new(sources.integrations, &{&1.id, &1})
    timezone = Profiles.timezone(profile)

    {events, booked} =
      events
      |> Enum.map(&Bookability.as_presented(&1, Map.get(by_id, &1.calendar_integration_id)))
      |> Enum.filter(&Bookability.busy_for_bookings?(&1, sources.overrides))
      |> ExternalCalendar.published_busy_periods(profile.user_id, window_start, window_end, opts)

    {Enum.flat_map(events, &event_interval(&1, timezone)), booked}
  end

  # An all-day event spans the owner's local day, as it does on the booking
  # page. A profile with no timezone is read as UTC, as its time off is.
  defp event_interval(%CalendarEvent{} = event, timezone) do
    case Events.to_interval(event, timezone) do
      {:ok, interval} -> [interval]
      :error -> []
    end
  end

  defp organizer_email(%ProfileSchema{user: %{email: email}})
       when is_binary(email) and email != "",
       do: email

  defp organizer_email(_profile), do: nil
end
