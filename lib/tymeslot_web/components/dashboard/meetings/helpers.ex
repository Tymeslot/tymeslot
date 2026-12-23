defmodule TymeslotWeb.Components.Dashboard.Meetings.Helpers do
  @moduledoc """
  Helpers for meeting display and policy checks in the dashboard.
  """

  alias Tymeslot.Bookings.Policy
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.Profiles
  alias TymeslotWeb.Dashboard.DashboardFormat

  @doc """
  Whether `meeting` is a group meeting: it has no single attendee, and its
  people are its participants. Anything but a stored meeting is not.
  """
  @spec group_meeting?(MeetingSchema.t() | map()) :: boolean()
  def group_meeting?(%MeetingSchema{} = meeting), do: Meetings.group?(meeting)
  def group_meeting?(_not_a_stored_meeting), do: false

  @doc """
  The participants loaded onto a group meeting, or `[]` when none are
  loaded. These are the live ones (see
  `Tymeslot.Meetings.with_live_participants/1`), except on a cancelled
  meeting in the meetings list, which also carries those who released their
  spot before it was cancelled.
  """
  @spec participants(Ecto.Schema.t() | map()) :: [Ecto.Schema.t()]
  def participants(%{participants: participants}) when is_list(participants), do: participants
  def participants(_meeting), do: []

  @doc """
  How many people a group meeting is with: the participants loaded onto it and
  the guests they bring, as the organiser's emails count them
  (`Tymeslot.Meetings.Seats.seats_taken/2`).
  """
  @spec people_count(MeetingSchema.t()) :: non_neg_integer()
  def people_count(meeting), do: Seats.seats_taken(participants(meeting), guests(meeting))

  @doc "The guests loaded onto a meeting, or `[]` when none are loaded."
  @spec guests(Ecto.Schema.t() | map()) :: [Ecto.Schema.t()]
  def guests(%{guests: guests}) when is_list(guests), do: guests
  def guests(_meeting), do: []

  @doc """
  Whether the meeting is over. A meeting awaiting a new time is not: the
  reschedule request voided its slot, and the request stays open after the
  original time has gone by, until it lapses and the meeting expires.
  """
  @spec past_meeting?(Ecto.Schema.t()) :: boolean()
  def past_meeting?(meeting) do
    not MeetingState.awaiting_new_time?(meeting) and Policy.meeting_is_past?(meeting)
  end

  # Policy helpers (surface booleans)
  @spec can_cancel?(Ecto.Schema.t()) :: boolean()
  def can_cancel?(meeting) do
    case Policy.can_cancel_meeting?(meeting) do
      :ok -> true
      {:error, _reason} -> false
    end
  end

  @doc """
  Whether the host may still add guests to this booking: the meeting takes
  guests from the host (`Guests.host_can_invite?/1`, which rules out a group
  meeting) and has room for another.

  The meeting type's `allow_guests` is deliberately not consulted — it governs
  what the person booking may do on the public form, not whom the host may
  invite to their own meeting afterwards.

  Counted from the guests preloaded onto the card, so a list of bookings does
  not turn into one query per row.
  """
  @spec can_add_guests?(Ecto.Schema.t() | map()) :: boolean()
  def can_add_guests?(%{guests: guests} = meeting) when is_list(guests),
    do: Guests.host_can_invite?(meeting) and length(guests) < Guests.max_guests()

  def can_add_guests?(meeting), do: Guests.host_can_invite?(meeting)

  @spec can_reschedule?(Ecto.Schema.t()) :: boolean()
  def can_reschedule?(meeting) do
    case Policy.can_host_change_time?(meeting) do
      :ok -> true
      {:error, _reason} -> false
    end
  end

  # Timezone + formatting helpers
  @spec get_meeting_timezone(Ecto.Schema.t() | nil, Ecto.Schema.t() | nil) :: String.t()
  # Organizer's timezone for the dashboard view
  def get_meeting_timezone(_meeting, profile), do: Profiles.timezone(profile)

  @doc "The meeting's full date in the organiser's timezone. See `DashboardFormat.long_date/1`."
  @spec format_meeting_date(Ecto.Schema.t(), String.t()) :: String.t()
  def format_meeting_date(meeting, timezone),
    do: meeting.start_time |> DashboardFormat.local_date(timezone) |> DashboardFormat.long_date()

  @doc """
  Formats a meeting's time range for the organiser's dashboard. See
  `DashboardFormat.time_range/4`.

  Takes the clock format explicitly rather than defaulting it: the dashboard is
  organiser-facing and must follow their preference, so a call site that has
  not thought about which clock to use should fail to compile rather than
  quietly pick one.
  """
  @spec format_meeting_time(Ecto.Schema.t(), String.t(), String.t()) :: String.t()
  def format_meeting_time(meeting, timezone, time_format),
    do: DashboardFormat.time_range(meeting.start_time, meeting.end_time, timezone, time_format)

  @doc """
  A time (anything with `start_time` and `end_time`, such as a calendar-move
  offer) as one short phrase, date then clock range, formatted exactly as the
  meeting card formats a meeting's own time.
  """
  @spec format_move_time(
          %{:start_time => DateTime.t(), :end_time => DateTime.t(), optional(atom()) => any()},
          String.t(),
          String.t()
        ) ::
          String.t()
  def format_move_time(times, timezone, time_format) do
    "#{format_meeting_date(times, timezone)}, #{format_meeting_time(times, timezone, time_format)}"
  end
end
