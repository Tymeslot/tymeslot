defmodule Tymeslot.Integrations.Calendar.CalDAV.BookedEvent do
  @moduledoc """
  Searches a CalDAV account for a booking's event, by the UID the event was
  created with, which it keeps when its host moves it to another calendar.

  ## Whose calendar

  An event found in another person's calendar may be their own copy of it: an
  imported invitation carries the same UID. Only one in a calendar of the
  account's own, or of the person the booking's calendar already belonged to,
  is taken for the booking's (`own_calendar/3`), or later changes would be
  written to somebody else's. A deletion cannot be taken back, so it needs more:
  the server's word that the calendar is the account's own (`deletable/3`).
  """

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalDAV.CalendarOwnership
  alias Tymeslot.Integrations.Calendar.CalDAV.Client
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Providers.CaldavCommon
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Integrations.Calendar.Shared.EventSearch
  alias Tymeslot.Integrations.Calendar.Shared.ProviderCommon
  alias Tymeslot.Profiles
  alias Tymeslot.Utils.UriUtils

  @typedoc "The paths of the calendars to ask, or why they could not be listed."
  @type calendars :: {:ok, [String.t()]} | {:error, term()}

  @doc """
  The client a search is made with. Knowing the stored calendars, discovery
  keeps one delegated to the account whose server does not answer, instead of
  leaving it out unasked.
  """
  @spec search_client(CalendarIntegrationSchema.t()) :: Client.t()
  def search_client(integration) do
    %{
      CaldavCommon.client_for_integration(integration)
      | known_calendars: integration.calendar_list || [],
        owner_timezone: Profiles.get_user_timezone(integration.user_id)
    }
  end

  @doc """
  Every calendar of the account the host can write to, listed once for all the
  events looked for. The integration's own calendars are among them in case the
  server's discovery does not list one. A search stops at the first calendar
  with the event, so other people's, which may hold a copy of it, come last, and
  after the account's own come those the integration does not list, which may be
  anybody's.
  """
  @spec calendars(CalendarIntegrationSchema.t(), Client.t()) :: calendars()
  def calendars(integration, client) do
    with {:ok, discovered} <- CaldavCommon.searchable_calendars(client) do
      {:ok,
       (discovered ++ ProviderCommon.caldav_writable_paths(integration))
       |> Enum.uniq()
       |> Enum.sort_by(&distance(integration, &1))}
    end
  end

  defp distance(integration, path) do
    case listed_calendar(integration, path) do
      nil -> 1
      listed -> if CalendarEntry.own?(listed), do: 0, else: 2
    end
  end

  @doc """
  Looks for the event with the UID `uid` in `calendars`, beginning no request
  after `deadline`, a time on the monotonic clock in milliseconds.

  Failing to list the calendars, or finding none, says nothing about the event,
  and neither does a calendar not asked for want of time.
  """
  @spec find(CalendarIntegrationSchema.t(), Client.t(), calendars(), String.t(), integer()) ::
          {:found, [CalendarEvent.t()]} | :gone | {:failed, term()}
  def find(_integration, _client, {:error, reason}, _uid, _deadline), do: {:failed, reason}

  def find(_integration, _client, {:ok, []}, _uid, _deadline),
    do: {:failed, :no_writable_calendars}

  def find(integration, client, {:ok, paths}, uid, deadline) do
    event_ref = %{uid: uid, calendar_integration_id: integration.id}

    answer =
      EventSearch.first_found(paths, fn path ->
        if before?(deadline),
          do: CaldavCommon.find_event_in(client, [path], event_ref),
          else: {:error, :out_of_time}
      end)

    case answer do
      {:ok, events} -> {:found, events}
      {:error, :not_found} -> :gone
      {:error, reason} -> {:failed, reason}
    end
  end

  @doc "Whether `deadline`, as `find/5` takes it, is still to come."
  @spec before?(integer()) :: boolean()
  def before?(deadline), do: Clock.monotonic_ms() < deadline

  @doc """
  Whether a search that failed for `reason` may be answered when it is made
  again. It is made with a login the server has just accepted, so a 401, a
  redirect (a provider in maintenance) or an answer that cannot be read is
  taken for a passing failure too.
  """
  @spec passing?(term()) :: boolean()
  def passing?(reason) when reason in [:unauthorized, :invalid_response, :out_of_time], do: true
  def passing?(:unreadable_calendar_data), do: true
  def passing?({:unexpected_status, status}) when status in 300..399, do: true
  def passing?(reason), do: CancellationCheck.passing_failure?(reason)

  @doc """
  The id of the calendar at `path` when an event found there is taken for that
  of a booking in `booked_path`, and nil when it is not.

  Nor is one taken in a calendar the integration does not list: later changes
  are written to the booking's `calendar_path`, which resolves only to a listed
  calendar.
  """
  @spec own_calendar(CalendarIntegrationSchema.t(), String.t() | nil, String.t() | nil) ::
          String.t() | nil
  def own_calendar(integration, booked_path, path) do
    listed = listed_calendar(integration, path)

    if listed != nil and
         owner_of(integration, path) in [nil, owner_of(integration, booked_path)],
       do: listed.id
  end

  @doc """
  Whether an event found in the calendar at `path` may be deleted there: only
  where the server says that the calendar is the account's own
  (`CalendarOwnership`), which one listed as another person's is not.

  `:unproven` leaves the event to the host. `{:error, reason}` when the server
  may answer later.
  """
  @spec deletable(CalendarIntegrationSchema.t(), Client.t(), String.t()) ::
          :ok | :unproven | {:error, term()}
  def deletable(integration, client, path) do
    if owner_of(integration, path) == nil,
      do: ask_owner(client, path),
      else: :unproven
  end

  defp ask_owner(client, path) do
    case CalendarOwnership.ask(client, path) do
      :own -> :ok
      :unproven -> :unproven
      {:error, reason} -> if passing?(reason), do: {:error, reason}, else: :unproven
    end
  end

  defp listed_calendar(integration, path),
    do: Enum.find(integration.calendar_list || [], &UriUtils.uri_safe_match?(&1.id, path))

  # The person whose calendar `path` is, nil for the account's own.
  defp owner_of(integration, path) do
    case listed_calendar(integration, path) do
      nil -> nil
      listed -> CalendarEntry.owner_label(listed)
    end
  end
end
