defmodule TymeslotWeb.Themes.Shared.ChosenLength do
  @moduledoc """
  The length a booking page is working with, for a meeting type that offers
  several (`Tymeslot.MeetingTypes.Lengths`).

  `:chosen_length_minutes` is the booker's pick — from the length step, or
  preselected by `?minutes=` on a direct link. A reschedule keeps the length
  of the booking it moves rather than asking for it again, read from the
  booking the page loaded (`:reschedule_context`). Neither is trusted on its
  own: `Tymeslot.Availability.Offer.duration_minutes/3` resolves either against
  the lengths the type actually offers, and the booking submit does the same.

  Kept out of the page's param and entry handlers, which only say *when* the
  length is settled; this module says how. The booking journey asks for the
  length through `Journey.Facts.Length`.

  A group type with fixed dates (`Tymeslot.MeetingTypes.FixedDates`) is as long
  as the date booked, whatever the type says, since its host may give each date
  a length of its own. `lengths/1` and `slot_minutes/1` read those from the
  dates the page lists (`:planned_sessions`); show a length through them rather
  than from the meeting type.
  """

  import Phoenix.Component, only: [assign: 3]

  alias Tymeslot.Availability.Offer
  alias Tymeslot.MeetingTypes.FixedDates
  alias Tymeslot.MeetingTypes.Lengths

  @doc """
  Whether the booker picks a length: the meeting type offers several, and
  this is not a reschedule, which keeps the length that was booked.
  """
  @spec choose?(map()) :: boolean()
  def choose?(assigns),
    do: Lengths.multiple?(assigns[:meeting_type]) and is_nil(assigns[:reschedule_meeting_uid])

  @doc """
  The length the booking is for as far as the page has settled it: the
  booked length on a reschedule, else the booker's pick, else nil. Not checked
  against the meeting type; `Offer.duration_minutes/3` does that.
  """
  @spec minutes(map()) :: pos_integer() | nil
  def minutes(assigns), do: booked_minutes(assigns) || assigns[:chosen_length_minutes]

  defp booked_minutes(%{reschedule_context: %{meeting: %{duration: minutes}}})
       when is_integer(minutes) and minutes > 0,
       do: minutes

  defp booked_minutes(_assigns), do: nil

  @doc """
  The meeting type as booked for the length in `minutes/1`, for code that
  reads a type's length from its `duration_minutes`, such as the calendar
  grids (`CalendarDays`): how long the booking is also decides how late a
  day can still start. `Offer.duration_minutes/3` decides, so a length the
  type does not offer leaves it at its primary one. Nil without a type.
  """
  @spec meeting_type(map()) :: map() | nil
  def meeting_type(%{meeting_type: %{duration_minutes: primary} = meeting_type} = assigns)
      when is_integer(primary),
      do: %{
        meeting_type
        | duration_minutes: Offer.duration_minutes(meeting_type, nil, minutes(assigns))
      }

  def meeting_type(assigns), do: assigns[:meeting_type]

  @doc """
  Every length the booking may have as far as the page has settled it,
  shortest first: one, unless the dates still in question differ. Those are
  the dates of a series booked or being chosen, else the ones the day and time
  picked leave, else all the page lists. Empty without a type.
  """
  @spec lengths(map()) :: [pos_integer()]
  def lengths(assigns) do
    case {assigns |> dates() |> Enum.map(&span_minutes/1), meeting_type(assigns)} do
      {[_first | _rest] = minutes, _meeting_type} -> minutes |> Enum.uniq() |> Enum.sort()
      {[], %{duration_minutes: minutes}} when is_integer(minutes) -> [minutes]
      {[], _no_length} -> []
    end
  end

  @doc """
  How long a booking of the day and time picked is: the date's own length on a
  fixed-date group type, else the length being booked. Nil without a type.
  """
  @spec slot_minutes(map()) :: pos_integer() | nil
  def slot_minutes(assigns) do
    case {on_slot(listed(assigns), assigns), meeting_type(assigns)} do
      {[session], _meeting_type} -> span_minutes(session)
      {_none, %{duration_minutes: minutes}} -> minutes
      {_none, _no_type} -> nil
    end
  end

  @doc """
  When the date picked ends, as the page lists it: what a submission says its
  booker was shown (`:shown_end`), so that a date given another length since
  is refused. Nil where the page lists no such date.
  """
  @spec shown_end(map()) :: DateTime.t() | nil
  def shown_end(assigns) do
    case on_slot(listed(assigns), assigns) do
      [%{ends_at: ends_at}] -> ends_at
      _not_listed -> nil
    end
  end

  @doc "As `shown_end/1`, for each of `starts`, the dates of a series."
  @spec shown_ends(map(), [DateTime.t()]) :: [DateTime.t() | nil]
  def shown_ends(assigns, starts) do
    ends = Map.new(listed(assigns), &{DateTime.to_unix(&1.starts_at), &1.ends_at})
    Enum.map(starts, &Map.get(ends, DateTime.to_unix(&1)))
  end

  @doc """
  Whether a date picked on the page as `before` has it, the slot or any later
  date of a series, ends at another time as `now` lists it. The assigns of one
  page around a refresh its visitor did not ask for: the new end takes the place
  of the one they were shown, so a submission would no longer tell. A date no
  longer listed is not a changed one.
  """
  @spec changed?(map(), map()) :: boolean()
  def changed?(before, now) do
    starts = picked_starts(before)

    before
    |> shown_ends(starts)
    |> Enum.zip(shown_ends(now, starts))
    |> Enum.any?(fn {was, is} -> was != nil and is not in [nil, was] end)
  end

  defp picked_starts(assigns) do
    later =
      case assigns do
        %{series_choice: %{mode: :flexible, starts: starts}} -> starts
        _one_date -> []
      end

    Enum.map(on_slot(listed(assigns), assigns), & &1.starts_at) ++ later
  end

  defp dates(assigns) do
    listed = listed(assigns)

    case assigns do
      %{series_meetings: [_first | _rest] = meetings} when listed != [] ->
        Enum.map(meetings, &%{starts_at: &1.start_time, ends_at: &1.end_time})

      %{series_choice: %{mode: :flexible, starts: starts}} ->
        narrow(listed, fn entry ->
          Enum.any?(starts, &(DateTime.compare(&1, entry.starts_at) == :eq))
        end)

      _one_date ->
        listed
        |> narrow(&(&1.date == assigns[:selected_date]))
        |> narrow(&(&1.time == assigns[:selected_time]))
    end
  end

  # Nothing picked yet, or a pick the list does not hold, leaves every date in
  # question.
  defp narrow(entries, picked?) do
    case Enum.filter(entries, picked?) do
      [] -> entries
      picked -> picked
    end
  end

  defp on_slot(entries, assigns),
    do:
      Enum.filter(
        entries,
        &(&1.date == assigns[:selected_date] and &1.time == assigns[:selected_time])
      )

  # The dates picked one by one; a package's are booked together, and each
  # shown with its own times.
  defp listed(%{planned_sessions: %{package: _package}}), do: []

  defp listed(%{planned_sessions: %{entries: entries}, meeting_type: meeting_type}),
    do: if(FixedDates.sessions?(meeting_type), do: entries, else: [])

  defp listed(_assigns), do: []

  defp span_minutes(%{starts_at: starts_at, ends_at: ends_at}),
    do: DateTime.diff(ends_at, starts_at, :minute)

  @doc """
  Takes a length named by `?minutes=` in the URL, when there is one.

  Only parsed here; whether the type offers it is decided where the length is
  used, so a length the type does not offer simply leaves the booker to choose.
  """
  @spec from_params(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def from_params(socket, params) do
    case Lengths.parse(params["minutes"]) do
      minutes when is_integer(minutes) -> assign(socket, :chosen_length_minutes, minutes)
      nil -> socket
    end
  end

  @doc """
  Drops the chosen length when the newly resolved `meeting_type` does not offer
  it: a length picked for one type means nothing for another, and the booker
  then chooses again.
  """
  @spec keep_if_offered(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def keep_if_offered(socket, meeting_type) do
    if Lengths.offers?(meeting_type, socket.assigns[:chosen_length_minutes]),
      do: socket,
      else: assign(socket, :chosen_length_minutes, nil)
  end
end
