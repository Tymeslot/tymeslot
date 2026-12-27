defmodule Tymeslot.Dashboard.DashboardContext do
  @moduledoc """
  Context module for dashboard business logic.
  """

  require Logger

  alias Tymeslot.AccountLimits.SendingBudget.RefusedBookings
  alias Tymeslot.Agenda
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.EmailSending
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Meetings.PackageDates
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Venues

  # One read, and one more if it fails.
  @status_reads 2

  @typep integration_status :: %{
           has_calendar: boolean(),
           calendar_ready: boolean(),
           refused_calendars: [String.t()],
           unreadable_calendars: [String.t()],
           has_calendar_connection: boolean(),
           has_video: boolean(),
           has_meeting_types: boolean()
         }

  @doc """
  Returns the default (empty) integration status map.
  Used as a fallback when the status cannot be read.
  """
  @spec default_integration_status() :: integration_status()
  def default_integration_status,
    do: %{
      has_calendar: false,
      calendar_ready: false,
      refused_calendars: [],
      unreadable_calendars: [],
      has_calendar_connection: false,
      has_video: false,
      has_meeting_types: false
    }

  @doc """
  Whether the user has set up each part the dashboard nudges them towards: a
  calendar a booking can be written to, a video integration and an active
  meeting type.

  `has_calendar` says only that such a calendar is connected (polls gate on
  it). `calendar_ready` says the booking page can actually offer times, which
  it cannot while any calendar's credentials are refused, named in
  `refused_calendars`, or while a server will not let a calendar that blocks
  times be read, named in `unreadable_calendars`. See
  `Calendar.booking_page_health/1`.
  `has_calendar_connection` says whether any calendar integration exists at
  all, active or not, so a host whose calendar stopped working can be told to
  repair it rather than to connect one; it is only read when no bookable
  calendar is connected, since one implies the other.

  Read fresh every time rather than cached, so a change made anywhere (another
  tab, a background job, a reconnect) shows on the next mount or refresh
  without any writer having to announce it. Each part is one or two small
  indexed queries on the user's own rows.

  A read that fails is made once more, and only then are the defaults given.
  """
  @spec get_integration_status(integer()) :: integration_status()
  def get_integration_status(user_id) when is_integer(user_id),
    do: read_integration_status(user_id, @status_reads)

  @spec get_integration_status(nil | any()) :: integration_status()
  def get_integration_status(_user_id), do: default_integration_status()

  defp read_integration_status(user_id, reads_left) do
    Map.merge(
      calendar_status(Calendar.booking_page_health(user_id), user_id),
      %{
        has_video: Video.has_active_integration?(user_id),
        has_meeting_types: MeetingTypes.has_active_meeting_types?(user_id)
      }
    )
  rescue
    # The dashboard acts on the status for as long as the page is open (links
    # to the booking page, new polls and the embed preview are off without a
    # calendar), so a passing failure must not decide it. A database that fails
    # twice leaves the dashboard up with the defaults rather than failing its
    # mount.
    exception ->
      Logger.warning("Integration status read failed",
        user_id: user_id,
        error: Exception.message(exception)
      )

      if reads_left > 1,
        do: read_integration_status(user_id, reads_left - 1),
        else: default_integration_status()
  end

  defp calendar_status(:taking_bookings, _user_id),
    do: %{
      has_calendar: true,
      calendar_ready: true,
      refused_calendars: [],
      unreadable_calendars: [],
      has_calendar_connection: true
    }

  # Only this branch pays for the extra lookup: a host with a bookable
  # calendar has a connection by definition.
  defp calendar_status(:no_calendar, user_id),
    do: %{
      has_calendar: false,
      calendar_ready: false,
      refused_calendars: [],
      unreadable_calendars: [],
      has_calendar_connection: Calendar.has_any_integration?(user_id)
    }

  # A refused calendar may sit beside a healthy one, so whether one is
  # connected at all is still its own question.
  defp calendar_status({:credentials_refused, names}, user_id),
    do: %{
      has_calendar: Calendar.has_bookable_integration?(user_id),
      calendar_ready: false,
      refused_calendars: names,
      unreadable_calendars: [],
      has_calendar_connection: true
    }

  defp calendar_status({:calendars_refused, names}, user_id),
    do: %{
      has_calendar: Calendar.has_bookable_integration?(user_id),
      calendar_ready: false,
      refused_calendars: [],
      unreadable_calendars: names,
      has_calendar_connection: true
    }

  @doc """
  Gather meeting settings data for a user (meeting types and video integrations).
  """
  @spec get_meeting_settings_data(integer()) :: %{
          meeting_types: list(),
          video_integrations: list(),
          calendar_integrations: list(),
          venues: list()
        }
  def get_meeting_settings_data(user_id) when is_integer(user_id) do
    %{
      meeting_types: user_id |> MeetingTypes.get_all_meeting_types() |> PackageDates.put_counts(),
      video_integrations: Video.list_active_integrations(user_id),
      calendar_integrations: Management.list_calendar_integrations(user_id),
      venues: Venues.list_venues(user_id)
    }
  end

  @spec get_meeting_settings_data(nil | any()) :: %{
          meeting_types: list(),
          video_integrations: list(),
          calendar_integrations: list(),
          venues: list()
        }
  def get_meeting_settings_data(_user_id),
    do: %{meeting_types: [], video_integrations: [], calendar_integrations: [], venues: []}

  @doc """
  Gets dashboard-specific data for a given action.

  For the `:overview` and `:calendar` actions, builds the live agenda
  (`Agenda.Day`) for the user in their timezone — the merged Today/Tomorrow
  view of bookings and synced calendar events. The calendar uses it for the
  "Up next" strip above the grid. The settings action loads the signed-in
  owner's redacted sending identity whether or not they may use it, so one
  who has lost access can still delete it. Other actions return an empty map.

  ## Examples

      iex> get_dashboard_data_for_action(user, "Europe/Berlin", :overview)
      %{agenda: %Tymeslot.Agenda.Day{}}

      iex> get_dashboard_data_for_action(user, "Europe/Berlin", :settings)
      %{smtp_settings: nil, smtp_settings_loaded: true}
  """
  @spec get_dashboard_data_for_action(map(), String.t() | nil, atom()) :: map()
  def get_dashboard_data_for_action(%{email: email, id: id} = user, timezone, :overview)
      when is_binary(email) do
    %{agenda: Agenda.day_agenda(user, timezone), refused_bookings: RefusedBookings.notice(id)}
  end

  def get_dashboard_data_for_action(%{email: email} = user, timezone, :calendar)
      when is_binary(email) do
    %{agenda: Agenda.day_agenda(user, timezone)}
  end

  def get_dashboard_data_for_action(%UserSchema{id: id} = user, _timezone, :settings)
      when is_integer(id) and id > 0 do
    case EmailSending.get_settings(user) do
      {:ok, settings} -> %{smtp_settings: settings, smtp_settings_loaded: true}
      {:error, :not_found} -> %{smtp_settings: nil, smtp_settings_loaded: true}
      {:error, _invalid_owner} -> %{}
    end
  end

  def get_dashboard_data_for_action(_user, _timezone, _action), do: %{}
end
