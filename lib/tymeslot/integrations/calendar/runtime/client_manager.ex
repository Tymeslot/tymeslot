defmodule Tymeslot.Integrations.Calendar.Runtime.ClientManager do
  @moduledoc """
  Creates and resolves calendar provider clients.

  Responsibilities:
  - Create provider-specific clients from integrations by dispatching to
    each provider's `build_client_configs/1` and `build_booking_client_config/1`
    behaviour callbacks
  - Resolve a runtime client from a Meeting/MeetingType/user-id context
  - Look up the booking integration info that the SaaS layer needs

  Booking-integration resolution and calendar-path resolution live in their
  own focused modules (`BookingIntegrationResolver` and
  `CalendarPathResolver`) and are composed here.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.AvailabilityView
  alias Tymeslot.Integrations.Calendar.BookingEligibility
  alias Tymeslot.Integrations.Calendar.CalDAV.HostAddresses
  alias Tymeslot.Integrations.Calendar.IntegrationLookup
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Providers.ProviderAdapter
  alias Tymeslot.Integrations.Calendar.Providers.ProviderRegistry
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Integrations.Calendar.Runtime.CalendarPathResolver
  alias Tymeslot.Integrations.Calendar.SystemPause
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Profiles

  @type user_id :: pos_integer()
  @type integration_id :: pos_integer()
  @type client :: map()

  @doc """
  The clients that read a user's calendars for availability: those of
  `availability_sources/1`, without the ids of unreadable integrations. A
  calendar set to show only gets none (see `AvailabilityView.of/1`);
  for every calendar the user has, use `clients_for_integration/1`.
  """
  @spec clients(user_id() | nil) :: [client()]
  def clients(user_id) do
    {clients, _unreadable_ids} = availability_sources(user_id)
    clients
  end

  @doc """
  The clients that read the user's blocking calendars, plus the ids of the
  active integrations with a blocking calendar that cannot be read: those
  whose credentials no longer decrypt, and those the system paused whose
  provider is read live (`SystemPause.effect/1`). A paused subscription or
  Exchange mailbox gets its clients as usual, since they answer from the
  event cache.

  Each integration is read through `AvailabilityView.of/1`, so a
  calendar set to show only gets no client and can never refuse a slot, and
  an integration with nothing blocking contributes none at all. The
  availability check must count such an integration as a calendar it could
  not read rather than one with no events, so those ids are returned rather
  than dropped; its calendar list is stored unencrypted, so one whose
  calendars all show only is left out instead.
  """
  @spec availability_sources(user_id() | nil) :: {[client()], [integration_id()]}
  def availability_sources(user_id) do
    case fetch_active_integrations(user_id) do
      {:ok, integrations, undecryptable} ->
        {closing, read} =
          Enum.split_with(integrations, &(SystemPause.effect(&1) == :closes_booking_page))

        clients =
          read
          |> Enum.map(&AvailabilityView.of/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.flat_map(&clients_for_integration/1)

        unreadable = closing ++ Enum.filter(undecryptable, &(AvailabilityView.of(&1) != nil))

        {clients, Enum.map(unreadable, & &1.id)}

      :not_found ->
        Logger.warning(
          "No calendar integrations configured. Please add calendar integrations in the dashboard."
        )

        {[], []}

      {:error, :user_id_required} ->
        Logger.warning(
          "User ID is required for calendar operations. Please ensure user context is available."
        )

        {[], []}
    end
  end

  @doc """
  Gets configured calendar clients for a single integration.
  """
  @spec clients_for_integration(map()) :: [client()]
  def clients_for_integration(integration) do
    create_clients_from_integration(integration, fn _config -> true end)
  end

  @doc """
  The clients of `clients_for_integration/1` for calendars the organiser can
  write to.

  A read-only calendar the organiser selected gets a read client so that its
  events block time, but an event Tymeslot wrote can never be in it, so a
  search for one leaves it out.
  """
  @spec writable_clients_for_integration(map()) :: [client()]
  def writable_clients_for_integration(integration) do
    create_clients_from_integration(integration, &write_target?/1)
  end

  @doc """
  The client a write for `user_id` falls back to when nothing names an
  integration: the user's booking client, or failing that the first writable
  calendar of an integration that can take bookings, whose credentials have
  not been refused and that the system has not paused. Never a read-only
  calendar or a subscribed feed, which `clients/1` includes so that their
  events block time, but which take no writes.
  """
  @spec client(user_id() | nil) :: client() | nil
  def client(user_id \\ nil) do
    booking_client(user_id) || first_writable_client(user_id)
  end

  @doc """
  Gets the calendar client for creating bookings from a Meeting,
  MeetingType, or bare user id context.

  A meeting whose integration no longer lists the calendar it was booked
  into gets `{:error, :booking_calendar_unavailable}`, as in
  `resolve_client/1`, rather than its integration's default calendar.

  A meeting's client names where it writes in `:sent_to`
  (`t:WriteRefusal.sent_to/0`): resolving the meeting again after a refused
  write could answer another integration.
  """
  @spec booking_client(
          user_id()
          | {integration_id(), user_id()}
          | MeetingSchema.t()
          | MeetingTypeSchema.t()
          | nil
        ) ::
          client() | nil | {:error, :booking_calendar_unavailable}
  def booking_client(context \\ nil)

  def booking_client(%MeetingSchema{} = meeting) do
    with %{} = integration <- BookingIntegrationResolver.resolve(meeting),
         %{} = client <- booking_client_for_meeting(integration, meeting) do
      Map.put(client, :sent_to, %{
        integration_id: integration.id,
        calendar_id: integration.default_booking_calendar_id
      })
    end
  end

  def booking_client(context) do
    context
    |> BookingIntegrationResolver.resolve()
    |> create_booking_client_from_integration()
  end

  @doc """
  Returns the integration id and calendar path that will be used for
  creating bookings, given a Meeting, MeetingType, or user id. The path is
  nil when the integration names no booking calendar of its own (a Google
  integration without a calendar list), and the provider then writes to its
  default calendar.
  """
  @spec get_booking_integration_info(user_id() | MeetingSchema.t() | MeetingTypeSchema.t()) ::
          {:ok, %{integration_id: integration_id(), calendar_path: String.t() | nil}}
          | {:error, atom()}
  def get_booking_integration_info(%MeetingSchema{} = meeting) do
    case BookingIntegrationResolver.resolve(meeting) do
      nil ->
        {:error, :no_integration}

      integration ->
        {:ok,
         %{
           integration_id: integration.id,
           calendar_path:
             booking_calendar_path(
               meeting.calendar_integration_id,
               meeting.calendar_path,
               integration
             )
         }}
    end
  end

  def get_booking_integration_info(%MeetingTypeSchema{} = mt) do
    case BookingIntegrationResolver.resolve(mt) do
      nil ->
        {:error, :no_integration}

      integration ->
        {:ok,
         %{
           integration_id: integration.id,
           calendar_path:
             booking_calendar_path(mt.calendar_integration_id, mt.target_calendar_id, integration)
         }}
    end
  end

  def get_booking_integration_info(user_id) when is_integer(user_id) do
    case BookingIntegrationResolver.resolve(user_id) do
      nil ->
        {:error, :no_integration}

      integration ->
        {:ok,
         %{
           integration_id: integration.id,
           calendar_path: CalendarPathResolver.resolve(integration)
         }}
    end
  end

  @doc """
  Gets a client by integration ID, validating user ownership.
  """
  @spec get_client_by_integration_id(integration_id(), user_id()) :: client() | nil
  def get_client_by_integration_id(integration_id, user_id) do
    case IntegrationLookup.fetch_integration_for_user(integration_id, user_id) do
      {:error, :not_found} ->
        nil

      {:ok, integration} ->
        booking_client_for_integration(integration)
    end
  end

  @doc """
  Resolves a calendar client from various context types.

  A meeting is resolved to the calendar it was booked into, and
  `{:error, :booking_calendar_unavailable}` when its integration no longer
  lists that calendar and cannot address its event elsewhere.
  """
  @spec resolve_client(user_id() | MeetingSchema.t() | {integration_id(), user_id()} | nil) ::
          client() | nil | {:error, :booking_calendar_unavailable}
  def resolve_client(context) do
    case context do
      %MeetingSchema{calendar_integration_id: integration_id} = meeting
      when is_integer(integration_id) ->
        meeting_client(meeting)

      %MeetingSchema{organizer_user_id: user_id} when is_integer(user_id) ->
        client(user_id)

      {integration_id, user_id} when is_integer(integration_id) and is_integer(user_id) ->
        get_client_by_integration_id(integration_id, user_id)

      user_id when is_integer(user_id) ->
        client(user_id)

      _other ->
        client()
    end
  end

  # --- Private Implementation ---

  # A meeting's event is rescheduled and cancelled in the calendar it was
  # booked into, which need not be its integration's default booking
  # calendar: addressed in the default one, an Outlook update or delete
  # misses the event. A meeting that recorded no calendar keeps the default.
  #
  # A recorded calendar the integration no longer lists (gone from a
  # rediscovery, such as a withdrawn delegation) builds no CalDAV client, and
  # the default one is no stand-in for it: a CalDAV event is addressed by its
  # uid under its collection, so in the default calendar a delete finds
  # nothing and counts as done, and an update misses the event or writes a
  # copy of it there. The write fails with `:booking_calendar_unavailable` instead, which
  # `Tymeslot.Meetings.CalendarEventSync` reports to the owner. Every other
  # provider builds a client for any calendar id, so never reaches it.
  defp meeting_client(%MeetingSchema{calendar_integration_id: integration_id} = meeting) do
    case IntegrationLookup.fetch_integration_for_user(integration_id, meeting.organizer_user_id) do
      {:error, :not_found} ->
        nil

      {:ok, integration} ->
        in_recorded_calendar(integration, meeting)
    end
  end

  defp booking_client_for_meeting(
         %{id: integration_id} = integration,
         %MeetingSchema{calendar_integration_id: integration_id} = meeting
       ),
       do: in_recorded_calendar(integration, meeting)

  defp booking_client_for_meeting(integration, _booked_elsewhere),
    do: booking_client_for_integration(integration)

  defp in_recorded_calendar(integration, %MeetingSchema{calendar_path: path} = meeting)
       when is_binary(path) do
    case integration
         |> BookingIntegrationResolver.booking_into(path)
         |> booking_client_for_integration() do
      nil ->
        Logger.warning("Recorded booking calendar unavailable; leaving its event untouched",
          meeting_id: meeting.id,
          integration_id: integration.id,
          provider: integration.provider
        )

        {:error, :booking_calendar_unavailable}

      client ->
        client
    end
  end

  defp in_recorded_calendar(integration, _meeting),
    do: booking_client_for_integration(integration)

  # The calendar a meeting or meeting type recorded belongs to the integration
  # it recorded. Once resolution has fallen through to another integration,
  # that calendar id names nothing there, so the fallback's own booking
  # calendar is used instead of carrying a foreign id onto it.
  defp booking_calendar_path(stored_id, stored_path, %{id: stored_id})
       when is_binary(stored_path),
       do: stored_path

  defp booking_calendar_path(_stored_id, _stored_path, integration),
    do: CalendarPathResolver.resolve(integration)

  defp create_clients_from_integration(integration, keep?) do
    with {:ok, provider} <- ProviderConfig.parse_known(integration.provider),
         provider_module when is_atom(provider_module) and provider_module != nil <-
           ProviderRegistry.get_provider_module(provider),
         true <- callback_exported?(provider_module, :build_client_configs, 1) do
      # Optional callback resolved at runtime via the guard above; apply/3
      # keeps the static type checker from flagging providers that omit it.
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      apply(provider_module, :build_client_configs, [integration])
      |> Enum.filter(keep?)
      |> Enum.map(&create_adapter_client(provider, &1))
      |> Enum.reject(&is_nil/1)
      |> with_host(provider, integration)
    else
      _other ->
        Logger.warning("Unknown or unsupported calendar provider",
          provider: LogFormat.reason(integration.provider)
        )

        []
    end
  end

  # The CalDAV family's reads mark the invitations its host declined
  # (`CalDAV.HostAddresses`) and place the events that name no zone on the
  # host's clock (`ICalNormaliser.FloatingTimes`); only they need to know who
  # the host is.
  defp with_host([], _provider, _integration), do: []

  defp with_host(clients, provider, integration) do
    if ProviderConfig.caldav_based?(provider) do
      addresses = HostAddresses.for_integration(integration)
      zone = Profiles.get_user_timezone(integration.user_id)

      Enum.map(clients, fn client ->
        client
        |> Map.put(:host_addresses, addresses)
        |> put_in([:client, Access.key!(:owner_timezone)], zone)
      end)
    else
      clients
    end
  end

  # A CalDAV config names its own collection and the integration's writable
  # ones (`ProviderCommon.caldav_build_client_configs/1`); it is compared
  # before `new/1`, which may rewrite the collection into the server's form.
  # Any other provider's client reaches the whole account.
  defp write_target?(%{calendar_path: path, writable_calendar_paths: writable})
       when is_list(writable),
       do: path in writable

  defp write_target?(_config), do: true

  defp create_booking_client_from_integration(nil), do: nil

  defp create_booking_client_from_integration(integration) do
    booking_client_for_integration(integration)
  end

  defp booking_client_for_integration(integration) do
    with {:ok, provider} <- ProviderConfig.parse_known(integration.provider),
         provider_module when is_atom(provider_module) and provider_module != nil <-
           ProviderRegistry.get_provider_module(provider),
         true <- callback_exported?(provider_module, :build_booking_client_config, 1),
         # credo:disable-for-next-line Credo.Check.Refactor.Apply
         %{} = config <- apply(provider_module, :build_booking_client_config, [integration]),
         %{} = client <- create_adapter_client(provider, config) do
      [client] |> with_host(provider, integration) |> hd()
    else
      _other -> nil
    end
  end

  # function_exported?/3 returns false for modules that haven't been loaded yet,
  # which silently turns optional callbacks into no-ops. Force-load first so the
  # check reflects what the module actually exports.
  defp callback_exported?(module, fun, arity) do
    Code.ensure_loaded?(module) and function_exported?(module, fun, arity)
  end

  defp create_adapter_client(provider_type, config) do
    case ProviderAdapter.new_client(provider_type, config, skip_validation: true) do
      %{client: _client, provider_module: _module, provider_type: _type} = adapter_client ->
        adapter_client

      {:error, reason} ->
        Logger.error("Failed to create calendar client",
          provider_type: provider_type,
          reason: reason
        )

        nil
    end
  end

  # Only an integration a booking could be written to: never a subscribed
  # feed (whose single calendar `write_target?/1` cannot tell from a writable
  # one), nor one whose credentials were refused or that the system paused.
  defp first_writable_client(user_id) do
    case fetch_active_integrations(user_id) do
      {:ok, integrations, _unreadable} ->
        integrations
        |> Enum.filter(
          &(BookingEligibility.bookable?(&1) and not SystemPause.awaiting_owner?(&1))
        )
        |> Enum.find_value(&List.first(writable_clients_for_integration(&1)))

      _none ->
        nil
    end
  end

  defp fetch_active_integrations(nil), do: {:error, :user_id_required}

  defp fetch_active_integrations(user_id) do
    case IntegrationLookup.partition_active_calendar_integrations(user_id) do
      {[], []} -> :not_found
      {integrations, unreadable} -> {:ok, integrations, unreadable}
    end
  end
end
