defmodule Tymeslot.Bookings.CalendarCheck do
  @moduledoc """
  The submit-time re-read of the organiser's connected calendars.

  A booking page draws its grid from cached, window-fetched events, so the host
  can block a time in Google, Outlook or CalDAV between the visitor seeing a
  slot and pressing the button. Both submits therefore re-read the calendars
  here, bypassing every cache, before anything is written:
  `Tymeslot.Bookings.Create` for a new booking, `Tymeslot.Bookings.Reschedule`
  for a move. Sharing one check is what stops the two from disagreeing about
  what "free" means.

  `probe/3` reports what the calendars said and leaves the decision to the
  caller. `enforce/3` adds the refusal policy both submits share: a genuine
  clash is refused, and so is a slot nothing could be read about, whatever
  the reason. `probe_many/3` and `enforce_many/3` answer the same for the
  sessions of a series from a single fetch.

  ## An unread calendar is not an empty one

  The grid the booker chose from was drawn from cached events, so it is no
  evidence that the slot is still free. A calendar that is down, hangs past
  the deadline or crashes its adapter therefore refuses the booking alike:
  confirming it would double-book the host over anything added since.

  ## The meeting being moved is not a conflict with itself

  A reschedule's fresh fetch returns the meeting's own provider event, because
  Tymeslot wrote it to the host's calendar when the booking was made. Left in,
  it would refuse every move onto a time overlapping (or, through a buffer,
  merely adjacent to) the slot the meeting already occupies, so a booking
  could not be nudged by fifteen minutes. Pass the meeting as `:exclude` and
  its mirror is dropped before the conflict check runs.
  `Tymeslot.Meetings.CalendarEventLink` owns the rule for which event that is,
  because the identifier the two sides share differs by provider family.

  ## "Treat as" choices

  The fresh events go through the same bookability rule as the booking page
  (`Tymeslot.Availability.Bookability.apply_to_busy/3`), so an all-day event
  the organiser treats as busy refuses here exactly when the page leaves it
  out, and one they treat as free is not a clash.

  ## A clash means the cached view is stale

  A clash `probe/3` finds is one the page's cached events did not know about,
  and a refused booker is sent back to pick another time from those same
  events. Left in place, the cache would offer them the time they just lost,
  and keep offering it to every visitor until it expired. So a clash records
  the host's availability as changed, and the reload reads the calendars
  again.
  """

  require Logger

  alias Tymeslot.AppEnv
  alias Tymeslot.Availability
  alias Tymeslot.Availability.Bookability
  alias Tymeslot.Availability.Calculate
  alias Tymeslot.Bookings.Validation
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar.Events, as: CalendarEvents
  alias Tymeslot.Integrations.HealthCheck.Alerting
  alias Tymeslot.Meetings.ExternalCalendar

  # How long a submit waits for the calendars. A booking is refused past it, so
  # it leaves room for a slow server that does answer: a CalDAV server without
  # a time-range index reads every event in the collection to answer. The
  # booker is waiting on the button meanwhile, so it stays well short of the
  # providers' own timeouts.
  @default_fetch_timeout_ms 10_000

  @typedoc """
  The slot to check. Any map carrying the two instants and the organiser
  qualifies, so `Create` passes its whole `booking_data` unchanged.
  """
  @type slot :: %{
          required(:start_datetime) => DateTime.t(),
          required(:end_datetime) => DateTime.t(),
          optional(:organizer_user_id) => pos_integer() | nil,
          optional(atom()) => term()
        }

  @typedoc "What the calendars said, unpoliced."
  @type probe_reason ::
          :organizer_required
          | :slot_unavailable
          | :some_calendars_unavailable
          | :all_calendars_unavailable
          | :timeout
          | :fetch_crashed
          | term()

  @typedoc "What the shared refusal policy decided."
  @type enforce_reason :: :organizer_required | :slot_unavailable | :availability_unverifiable

  @doc """
  Reads the organiser's calendars afresh and reports whether `slot` is free.

  Returns `:ok`, `{:error, :slot_unavailable}` for a clash,
  `{:error, :fetch_crashed}` when the fetch itself crashed,
  `{:error, :timeout}` when it outlasted the deadline, and the calendar
  layer's own reason for everything else, so a caller can tell a clash from
  an unreachable provider. Most callers want `enforce/3` instead.

  The deadline is `config :tymeslot, :calendar_check_timeout_ms`, by default
  #{@default_fetch_timeout_ms} ms.

  The fetch runs in an unlinked task, so a provider adapter that raises is
  reported here as `:fetch_crashed` instead of taking the caller (the
  booker's LiveView) down with it.

  Options:

    * `:exclude` - a meeting, or a list of meetings, whose own provider
      events must not count as a conflict: the meeting being moved, the
      group meeting a seat joins, or the one a seat move vacates.
      See the module doc.
  """
  @spec probe(slot(), map(), keyword()) :: :ok | {:error, probe_reason()}
  def probe(slot, config, opts \\ [])

  def probe(%{organizer_user_id: organizer_user_id} = slot, config, opts)
      when is_integer(organizer_user_id) do
    range = fetch_range(slot, Calculate.config_buffers(config))

    with {:ok, blocking} <- fetch_blocking(organizer_user_id, range, opts) do
      slot
      |> check_slot(blocking, config)
      |> tap(&invalidate_on_clash(&1, organizer_user_id))
    end
  end

  def probe(_slot, _config, _opts), do: {:error, :organizer_required}

  defp invalidate_on_clash({:error, :slot_unavailable}, organizer_user_id),
    do: Availability.changed(organizer_user_id)

  defp invalidate_on_clash(_result, _organizer_user_id), do: :ok

  @doc """
  `probe/3` with the refusal policy both submits share applied.

  A clash refuses with `:slot_unavailable`. Calendars that could not be read
  in full, for any reason, refuse with `:availability_unverifiable`, which the
  booker is told to try again later, since every other slot would be refused
  the same way; the refusal is logged and counted for `HealthCheck.Alerting`.

  Takes the same options as `probe/3`.
  """
  @spec enforce(slot(), map(), keyword()) :: :ok | {:error, enforce_reason()}
  def enforce(slot, config, opts \\ []) do
    with {:error, reason} <- probe(slot, config, opts),
         do: refuse(reason, Map.get(slot, :organizer_user_id))
  end

  @doc """
  `probe/3` for many slots of one organiser at once, as a series asks: one
  fresh fetch over `[earliest start - before-buffer, latest end + after-buffer]`,
  then each slot weighed exactly as `probe/3` weighs one.

  Returns `{:ok, %{busy: starts}}`, the set of slot starts that clash, or the
  same errors as `probe/3`. Every slot must belong to the same organiser.

  Takes the same options as `probe/3`.
  """
  @spec probe_many([slot()], map(), keyword()) ::
          {:ok, %{busy: MapSet.t(DateTime.t())}} | {:error, probe_reason()}
  def probe_many(slots, config, opts \\ [])

  def probe_many([], _config, _opts), do: {:ok, %{busy: MapSet.new()}}

  def probe_many([%{organizer_user_id: organizer_user_id} | _rest] = slots, config, opts)
      when is_integer(organizer_user_id) do
    buffers = Calculate.config_buffers(config)

    {start_date, end_date} =
      slots
      |> Enum.map(&fetch_range(&1, buffers))
      |> Enum.unzip()
      |> then(fn {starts, ends} -> {Enum.min(starts, Date), Enum.max(ends, Date)} end)

    with {:ok, blocking} <- fetch_blocking(organizer_user_id, {start_date, end_date}, opts) do
      busy =
        for slot <- slots, check_slot(slot, blocking, config) != :ok, into: MapSet.new() do
          slot.start_datetime
        end

      {:ok, %{busy: busy}}
    end
  end

  def probe_many(_slots, _config, _opts), do: {:error, :organizer_required}

  @doc """
  `probe_many/3` with `enforce/3`'s refusal policy: calendars that could not
  be read in full refuse the whole set with `:availability_unverifiable`.

  Takes the same options as `probe/3`.
  """
  @spec enforce_many([slot()], map(), keyword()) ::
          {:ok, %{busy: MapSet.t(DateTime.t())}}
          | {:error, :organizer_required | :availability_unverifiable}
  def enforce_many(slots, config, opts \\ []) do
    with {:error, reason} <- probe_many(slots, config, opts),
         do: refuse(reason, slots |> hd() |> Map.get(:organizer_user_id))
  end

  # The refusal policy `enforce/3` and `enforce_many/3` share. Anything but a
  # clash means the calendars were not read in full.
  defp refuse(reason, _organizer_user_id)
       when reason in [:organizer_required, :slot_unavailable],
       do: {:error, reason}

  defp refuse(reason, organizer_user_id) do
    Logger.warning("Calendar availability could not be verified, refusing booking",
      reason: LogFormat.reason(reason),
      organizer_user_id: organizer_user_id
    )

    Alerting.track_availability({:error, reason}, organizer_user_id)

    {:error, :availability_unverifiable}
  end

  # One fresh read of the organiser's calendars over `{start_date, end_date}`,
  # less the mirrors of the meetings `opts[:exclude]` names. The fetch runs in
  # an unlinked task, so a provider adapter that raises is reported as
  # `:fetch_crashed` instead of taking the caller down with it.
  defp fetch_blocking(organizer_user_id, {start_date, end_date}, opts) do
    timeout_ms =
      AppEnv.get_env(:tymeslot, :calendar_check_timeout_ms, @default_fetch_timeout_ms)

    fetch =
      Tasks.async_nolink(Tymeslot.TaskSupervisor, fn ->
        CalendarEvents.get_events_for_range_fresh(organizer_user_id, start_date, end_date)
      end)

    case Task.yield(fetch, timeout_ms) || Task.shutdown(fetch) do
      {:ok, {:ok, events}} ->
        {:ok,
         events
         |> Bookability.apply_to_busy(organizer_user_id, {start_date, end_date})
         |> ExternalCalendar.reject_calendar_event_mirrors(Keyword.get(opts, :exclude))}

      {:ok, {:error, reason}} ->
        {:error, reason}

      {:exit, reason} ->
        Logger.error("Calendar availability check crashed",
          organizer_user_id: organizer_user_id,
          reason: LogFormat.reason(reason)
        )

        {:error, :fetch_crashed}

      nil ->
        Logger.warning("Calendar availability check timed out",
          organizer_user_id: organizer_user_id,
          timeout_ms: timeout_ms
        )

        {:error, :timeout}
    end
  end

  # Whether one slot clashes with the events read, by the overlap and buffer
  # rules of the booking path: the one rule `probe/3` and `probe_many/3` share.
  defp check_slot(
         %{start_datetime: start_datetime, end_datetime: end_datetime},
         blocking,
         config
       ),
       do: Validation.validate_no_conflicts(start_datetime, end_datetime, blocking, config)

  # The fetch asks providers for whole UTC days, so the range has to be derived
  # from the slot's own UTC instants rather than from the visitor's local date:
  # 10:00 in Auckland is the previous day in UTC, and a range built from the
  # local date would not contain the slot at all. The buffers are folded in
  # because a conflict is anything within the before-buffer ahead of the slot
  # or the after-buffer behind it, and either can reach a neighbouring day.
  #
  # The range is then padded by a day each side, because an all-day event
  # blocks the host's local day (`Availability.Events.to_interval/2`), which
  # can sit in the UTC day before or after the slot's: for a host in Honolulu
  # a 15:00 slot is the next UTC day, and a provider asked only about that day
  # would not return the host's all-day event at all.
  defp fetch_range(
         %{start_datetime: start_datetime, end_datetime: end_datetime},
         {buffer_before, buffer_after}
       ) do
    {
      start_datetime |> utc_date(-buffer_before) |> Date.add(-1),
      end_datetime |> utc_date(buffer_after) |> Date.add(1)
    }
  end

  defp utc_date(datetime, offset_minutes) do
    datetime
    |> DateTime.add(offset_minutes, :minute)
    |> DateTime.shift_zone!("Etc/UTC")
    |> DateTime.to_date()
  end
end
