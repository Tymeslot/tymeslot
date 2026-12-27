defmodule TymeslotWeb.Dashboard.Polls.SlotWarnings do
  @moduledoc """
  The advisory warnings under the create form's candidate-time rows
  (`PollForm`): a time inside the host's time off, a time another booking of
  theirs holds, and a time that clashes with an event in their calendar. None
  stops a poll being saved. Confirmation refuses the first two, but does not
  read the connected calendars, so a calendar that could not be read is said to
  be unchecked (`unread_notice/1`) rather than left to look clear.

  The rows are read as `ranges/3`, each keyed by its row, and both checks
  answer by the keys of the rows they flag. `booked_message/1` words a time
  another booking holds, here and in the poll's results.
  """
  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Polls
  alias Tymeslot.Polls.SlotHealth
  alias TymeslotWeb.Components.CoreComponents.Icons
  alias TymeslotWeb.Dashboard.Polls.{CandidateTimes, LocalTime}

  @conflict_timeout 6_000

  @typedoc "Why a row is flagged: a calendar event, or another booking (`SlotHealth`)."
  @type clash :: :conflict | :taken | :held

  @type range :: %{id: non_neg_integer(), start_time: DateTime.t(), end_time: DateTime.t()}

  @doc """
  The rows that name a time, read in `timezone`, as ranges `minutes` long.
  Empty without a usable length: the duration field shows its own error on
  save.
  """
  @spec ranges([CandidateTimes.row()], String.t(), integer() | nil) :: [range()]
  def ranges(rows, timezone, minutes) when is_integer(minutes) and minutes > 0 do
    for %{key: key, value: value} <- rows,
        start_time = LocalTime.to_utc(value, timezone),
        start_time != nil,
        do: %{
          id: key,
          start_time: start_time,
          end_time: DateTime.add(start_time, minutes, :minute)
        }
  end

  def ranges(_rows, _timezone, _minutes), do: []

  @doc "The keys of the `ranges` that fall within `user_id`'s time off."
  @spec time_off_keys(integer(), [range()]) :: MapSet.t()
  def time_off_keys(_user_id, []), do: MapSet.new()

  def time_off_keys(user_id, [first | _rest] = ranges) do
    minutes = DateTime.diff(first.end_time, first.start_time, :minute)
    clashing = Polls.starts_during_time_off(user_id, Enum.map(ranges, & &1.start_time), minutes)
    for range <- ranges, range.start_time in clashing, into: MapSet.new(), do: range.id
  end

  @doc """
  What each of the `ranges` clashes with, by the key of its row and only for
  those that clash, and whether the calendar went unread (a slow or failed
  fetch, `SlotHealth.check_within/2`), in which case only the rows another
  booking holds are flagged. Fetches the calendar, so the form runs it off the
  LiveView process. `poll_id`, the draft's when there is one, only labels the
  log of a failed fetch.
  """
  @spec calendar_check(integer(), Ecto.UUID.t() | nil, [range()]) ::
          %{clashes: %{non_neg_integer() => clash()}, unread?: boolean()}
  def calendar_check(user_id, poll_id, ranges) do
    health =
      SlotHealth.check_within(
        %{id: poll_id, user_id: user_id, time_slots: ranges},
        @conflict_timeout
      )

    %{
      clashes: Map.filter(health, fn {_key, status} -> status in [:conflict, :taken, :held] end),
      unread?: Enum.any?(health, &match?({_key, :unknown}, &1))
    }
  end

  attr :rest, :global

  @doc "The line said once, for all the times, when the calendar went unread."
  @spec unread_notice(map()) :: Phoenix.LiveView.Rendered.t()
  def unread_notice(assigns) do
    ~H"""
    <p class="flex items-center gap-1 text-token-xs text-amber-700" {@rest}>
      <Icons.icon name="hero-exclamation-triangle-mini" class="w-4 h-4 shrink-0" />
      {dgettext("dashboard_polls", "Your calendar could not be checked, so clashes are not flagged.")}
    </p>
    """
  end

  attr :key, :integer, required: true
  attr :time_off?, :boolean, required: true
  attr :clash, :atom, required: true, values: [nil, :conflict, :taken, :held]

  @doc "The warnings under the row under `key`."
  @spec warnings(map()) :: Phoenix.LiveView.Rendered.t()
  def warnings(assigns) do
    ~H"""
    <p
      :if={@time_off?}
      data-testid="poll-slot-time-off-warning"
      data-slot-key={@key}
      class="flex items-center gap-1 text-token-xs text-amber-700"
    >
      <Icons.icon name="hero-exclamation-triangle-mini" class="w-4 h-4 shrink-0" />
      {dgettext(
        "dashboard_polls",
        "This time falls within your time off, so it can't be confirmed while that stays in place."
      )}
    </p>
    <p
      :if={@clash}
      data-testid={
        if @clash == :conflict, do: "poll-slot-conflict-warning", else: "poll-slot-booked-warning"
      }
      data-slot-key={@key}
      class="flex items-center gap-1 text-token-xs text-amber-700"
    >
      <Icons.icon name="hero-calendar-mini" class="w-4 h-4 shrink-0" />
      {clash_message(@clash)}
    </p>
    """
  end

  defp clash_message(:conflict),
    do: dgettext("dashboard_polls", "This time clashes with an event in your calendar.")

  defp clash_message(booked), do: booked_message(booked)

  @doc """
  What to say of a time another booking holds. It names neither the booking nor
  what it waits for: an unpaid or unverified one is not shown to the host
  anywhere else.
  """
  @spec booked_message(:taken | :held) :: String.t()
  def booked_message(:taken), do: dgettext("dashboard_polls", "Another booking has this time.")

  def booked_message(:held),
    do:
      dgettext(
        "dashboard_polls",
        "Someone is booking this time right now. It may be free again within the hour."
      )
end
