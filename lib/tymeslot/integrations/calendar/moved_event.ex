defmodule Tymeslot.Integrations.Calendar.MovedEvent do
  @moduledoc """
  Where a booking's event is once its calendar has none at the id the booking
  was given.

  Such an answer does not say that the event was deleted: the host may have
  moved it to another of their calendars. Outlook gives it another id there, so
  it is looked for by its iCalendar UID (`Outlook.BookedEvent`). Google keeps
  its id, by which the other calendars are asked (`Google.BookedEvent`), and a
  CalDAV server the UID the booking gave it (`CalDAV.BookedEvent`).
  Exchange gives it another id, too, and is asked by its iCalendar UID
  (`Exchange.BookedEvent`). Any other provider's answer is taken as it is.
  """

  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalDAV.BookedEvent, as: CalDAVBookedEvent
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.Exchange.BookedEvent, as: ExchangeBookedEvent
  alias Tymeslot.Integrations.Calendar.Google.BookedEvent, as: GoogleBookedEvent
  alias Tymeslot.Integrations.Calendar.Google.WritableCalendars
  alias Tymeslot.Integrations.Calendar.Outlook.BookedEvent
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Shared.ProviderCommon
  alias Tymeslot.Meetings.MeetingSchema

  # How long the search of a CalDAV account may go on beginning requests. The
  # write it is made for has to end within `WriteDeadline`.
  @caldav_search_ms :timer.seconds(30)

  @doc """
  Looks for the event of `meeting`, which an update or a delete has just been
  told is not there.

    * `{:moved, event_id, calendar_id}`: it is in another calendar, under
      `event_id` there;
    * `{:document, event, calendar_id}`: a CalDAV server has it in that
      calendar, as the resource `event` was read from, which need not have the
      name the booking's UID gives it;
    * `{:unclaimed, event}`: a CalDAV server has it only in a calendar that is
      not taken for the host's: one the integration does not list, or another
      person's, who may have a copy of their own;
    * `:in_place`: it is where the booking has it after all;
    * `:gone`: it was deleted;
    * `:unknown`: its id is gone, and nothing can tell whether the event is,
      since its UID was never learnt or only a guest's copy of it was found;
    * `{:error, reason}`: the search failed, which says nothing of the event.
      `:event_search_refused` is a calendar's lasting refusal to be searched.

  May call the provider, so never to be called inside a transaction.
  """
  @spec locate(MeetingSchema.t()) ::
          {:moved, String.t(), String.t()}
          | {:document, CalendarEvent.t(), String.t()}
          | {:unclaimed, CalendarEvent.t()}
          | :in_place
          | :gone
          | :unknown
          | {:error, term()}
  def locate(%MeetingSchema{provider_event_id: event_id} = meeting) do
    case integration(meeting) do
      nil ->
        :gone

      %{provider: provider} = integration when provider in ["outlook", "google", "exchange"] ->
        # An event Tymeslot has no id for was never known to be written.
        if event_id in [nil, ""],
          do: :gone,
          else: locate_by_id(provider, integration, meeting)

      %{provider: provider} = integration ->
        if ProviderConfig.caldav_based?(provider),
          do: locate_in_caldav(integration, meeting),
          else: :gone
    end
  end

  defp locate_by_id("outlook", integration, %{provider_event_id: event_id} = meeting) do
    ref = %{
      provider_event_id: event_id,
      ical_uid: known_uid(integration, meeting, event_id),
      calendar_id: meeting.calendar_path || integration.default_booking_calendar_id
    }

    integration |> BookedEvent.locate(ref) |> answer(ref)
  end

  defp locate_by_id("google", integration, meeting), do: locate_in_google(integration, meeting)

  defp locate_by_id("exchange", integration, %{provider_event_id: event_id} = meeting) do
    ical_uid = known_uid(integration, meeting, event_id)

    ref = %{
      provider_event_id: event_id,
      ical_uid: ical_uid,
      start: written_start(integration, meeting, ical_uid),
      calendar_integration_id: integration.id
    }

    ExchangeBookedEvent.locate(
      integration,
      ref,
      meeting.calendar_path || Defaults.booking_calendar_id(integration)
    )
  end

  # When the item starts, which is not when the booking does while a new time is
  # still to be written: the cached row has the time last read or written.
  defp written_start(integration, %{provider_event_id: event_id} = meeting, ical_uid) do
    identifiers = Enum.reject([event_id, ical_uid], &is_nil/1)

    case ProviderCalendarEventQueries.get_by_identifiers(integration.id, identifiers) do
      {:ok, %{start_at: %DateTime{} = start}} -> start
      _uncached_or_all_day -> meeting.start_time
    end
  end

  defp answer({:ok, {_raw, :in_place}}, _ref), do: :in_place
  defp answer({:ok, {%{"id" => id}, {:moved, calendar_id}}}, _ref), do: {:moved, id, calendar_id}
  defp answer({:error, :not_found}, _ref), do: :gone
  defp answer({:error, :guest_copy}, _ref), do: :unknown
  defp answer({:error, :unconfirmed}, %{ical_uid: nil}), do: :unknown
  defp answer(failure, _ref), do: BookedEvent.search_error(failure)

  defp locate_in_google(integration, %{provider_event_id: event_id} = meeting) do
    asked = [meeting.calendar_path || Defaults.booking_calendar_id(integration)]

    with {:ok, calendars} <- WritableCalendars.list(integration),
         {:ok, {event, calendar_id}} <-
           GoogleBookedEvent.elsewhere(integration, calendars, event_id, asked) do
      {:moved, event["id"], calendar_id}
    else
      {:error, :not_found} ->
        :gone

      failure ->
        if GoogleBookedEvent.passing?(failure),
          do: BookedEvent.search_error(failure),
          else: {:error, :event_search_refused}
    end
  end

  defp locate_in_caldav(integration, meeting) do
    deadline = Clock.monotonic_ms() + @caldav_search_ms
    client = CalDAVBookedEvent.search_client(integration)
    calendars = integration |> CalDAVBookedEvent.calendars(client) |> or_known(integration)

    case CalDAVBookedEvent.find(integration, client, calendars, meeting.calendar_uid, deadline) do
      {:found, [event | _occurrences]} ->
        case CalDAVBookedEvent.own_calendar(
               integration,
               meeting.calendar_path,
               event.provider_calendar_id
             ) do
          nil -> {:unclaimed, event}
          calendar_id -> {:document, event, calendar_id}
        end

      :gone ->
        :gone

      {:failed, reason} ->
        if CalDAVBookedEvent.passing?(reason),
          do: BookedEvent.search_error({:error, reason}),
          else: {:error, :event_search_refused}
    end
  end

  @doc """
  Whether `event`, which `locate/1` found on a CalDAV server for `meeting`, may
  be deleted where it is (`CalDAV.BookedEvent.deletable/3`): `:unproven` when it
  may be another person's copy, and `{:error, reason}` when the server gives no
  answer for the moment.

  Calls the server, so never to be called inside a transaction.
  """
  @spec deletable(MeetingSchema.t(), CalendarEvent.t()) :: :ok | :unproven | {:error, term()}
  def deletable(%MeetingSchema{} = meeting, %CalendarEvent{provider_calendar_id: path}) do
    case integration(meeting) do
      nil ->
        :unproven

      integration ->
        client = CalDAVBookedEvent.search_client(integration)

        with {:error, reason} <-
               CalDAVBookedEvent.deletable(integration, client, path),
             do: BookedEvent.search_error({:error, reason})
    end
  end

  # A server that never lists its calendars leaves those the integration knows.
  defp or_known({:ok, _paths} = listed, _integration), do: listed

  defp or_known({:error, reason} = error, integration) do
    if CalDAVBookedEvent.passing?(reason),
      do: error,
      else: {:ok, ProviderCommon.caldav_writable_paths(integration)}
  end

  @doc """
  What the deletion of `meeting`'s event is told, so that a moved one is not
  taken for deleted: Outlook looks for it itself, by its iCalendar UID, and is to
  say when nothing proves it gone (`:event_absence_unproven`). The other
  providers are to say that it is not there, for `locate/1` to be asked.
  """
  @spec delete_opts(MeetingSchema.t()) :: keyword()
  def delete_opts(%MeetingSchema{provider_event_id: event_id} = meeting) do
    case integration(meeting) do
      %{provider: "outlook"} -> [ical_uid: ical_uid(meeting, event_id), unproven: :error]
      _another_provider_or_none -> [missing: :error]
    end
  end

  @doc """
  The iCalendar UID by which `event_id`, an event `meeting` has or had, is
  found once it has moved. nil when it is not known, or its provider does not
  give a moved event another id.
  """
  @spec ical_uid(MeetingSchema.t(), String.t() | nil) :: String.t() | nil
  def ical_uid(%MeetingSchema{} = meeting, event_id) do
    case integration(meeting) do
      %{provider: "outlook"} = integration when event_id not in [nil, ""] ->
        known_uid(integration, meeting, event_id)

      _keeps_its_id_or_none ->
        nil
    end
  end

  defp integration(%{calendar_integration_id: id}) when is_integer(id) do
    case CalendarIntegrationQueries.get(id) do
      {:ok, integration} -> integration
      {:error, _reason} -> nil
    end
  end

  defp integration(_meeting), do: nil

  # A booking made before its event's UID was kept has it from the last sync.
  defp known_uid(
         _integration,
         %{provider_event_id: event_id, provider_event_ical_uid: uid},
         event_id
       )
       when is_binary(uid),
       do: uid

  defp known_uid(integration, _meeting, event_id),
    do: integration |> BookedEvent.ical_uids([event_id]) |> Map.get(event_id)
end
