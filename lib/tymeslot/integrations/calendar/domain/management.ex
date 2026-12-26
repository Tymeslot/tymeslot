defmodule Tymeslot.Integrations.Calendar.Management do
  @moduledoc """
  Context for calendar integration CRUD operations.

  Handles creation, reading, updating, and deletion of calendar integrations,
  separated from primary calendar logic and discovery operations.
  """

  alias Tymeslot.AccountLimits.AccountTotals
  alias Tymeslot.Availability
  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationActivationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.Discovery
  alias Tymeslot.Integrations.Calendar.IntegrationLookup
  alias Tymeslot.Integrations.Calendar.IntegrationWrites
  alias Tymeslot.Integrations.Calendar.Preferences
  alias Tymeslot.Integrations.Calendar.PrimaryElection
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Integrations.Calendar.WriteRefusal
  alias Tymeslot.Integrations.HealthCheck.UserRecovery
  alias Tymeslot.Integrations.Shared.Providers.Families
  alias Tymeslot.Integrations.Telemetry
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  require Logger

  @type user_id :: integer()
  @type integration_id :: integer()
  @type integration_attrs :: map()

  @typedoc "Why a booking write was refused as unauthorised; see `settle_refused_write/2`."
  @type write_refusal ::
          :unauthorized | :access_refused | :login_refused | :former_calendar_refused

  @doc """
  Lists all calendar integrations for a user.
  """
  @spec list_calendar_integrations(user_id()) :: [CalendarIntegrationSchema.t()]
  def list_calendar_integrations(user_id) do
    CalendarIntegrationQueries.list_all_for_user(user_id)
  end

  @doc """
  Lists the user's active calendar integrations whose credentials can be read,
  decrypted; see `IntegrationLookup.list_active_calendar_integrations/1`.
  """
  @spec list_active_calendar_integrations(user_id()) :: [CalendarIntegrationSchema.t()]
  defdelegate list_active_calendar_integrations(user_id), to: IntegrationLookup

  defdelegate get_or_create_preferences(user_id), to: Preferences
  defdelegate get_week_start(user_id), to: Preferences
  defdelegate save_preferences(user_id, attrs), to: Preferences

  @doc """
  Gets a single calendar integration for its owner, returning a two-outcome
  tuple; see `IntegrationLookup.fetch_integration_for_user/2`.
  """
  @spec get_calendar_integration(integration_id(), user_id()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, :not_found}
  defdelegate get_calendar_integration(integration_id, user_id),
    to: IntegrationLookup,
    as: :fetch_integration_for_user

  @doc """
  Fetches a calendar integration by ID for a user; see
  `IntegrationLookup.fetch_integration_for_user/2`.
  """
  @spec fetch_integration_for_user(integration_id(), user_id()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, :not_found}
  defdelegate fetch_integration_for_user(integration_id, user_id), to: IntegrationLookup

  @doc """
  Creates a new calendar integration.
  Automatically sets as primary if it's the user's first calendar.

  A CalDAV-family integration is refused with `{:error, %{discovery: message}}`
  when there is nothing for it to sync — see
  `Tymeslot.Integrations.Calendar.Discovery.maybe_discover_calendars/1`, which
  resolves the calendar selection before anything is written.
  """
  @spec create_calendar_integration(integration_attrs()) ::
          {:ok, CalendarIntegrationSchema.t()}
          | {:error, Ecto.Changeset.t() | %{discovery: String.t()} | AccountTotals.refusal()}
  def create_calendar_integration(attrs) do
    with {:ok, discovered_attrs} <- Discovery.maybe_discover_calendars(attrs),
         {:ok, integration} <- insert_integration(discovered_attrs),
         {:ok, final_integration} <- Defaults.ensure_default_booking_calendar(integration) do
      Telemetry.connected(:calendar, final_integration.provider)

      {:ok, final_integration}
    else
      other -> other
    end
  end

  @doc """
  Inserts an integration and, when it is bookable and its user has no active
  primary calendar, makes it the primary, both under the primary lock (see
  `Tymeslot.Integrations.Calendar.PrimaryElection`). For every path that
  creates an integration, including an OAuth callback, which has already
  resolved its calendars.

  A user already holding their total of calendar integrations is refused with
  `{:error, {:total_reached, :calendar_integrations}}`
  (`Tymeslot.AccountLimits.AccountTotals`), counted under the same lock so that
  concurrent connections cannot pass it together.
  """
  @spec insert_integration(%{required(:user_id) => user_id(), optional(atom()) => term()}) ::
          {:ok, CalendarIntegrationSchema.t()}
          | {:error, Ecto.Changeset.t() | AccountTotals.refusal()}
  def insert_integration(%{user_id: user_id} = attrs) do
    PrimaryElection.under_lock(user_id, fn ->
      with :ok <- AccountTotals.check(:calendar_integrations, user_id),
           {:ok, integration} <- CalendarIntegrationQueries.create(attrs) do
        PrimaryElection.adopt_if_vacant(integration)
        integration
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Toggle an integration and rebalance the user's primary calendar atomically.
  Ensures that primary rules are preserved even under concurrent updates.

  Reactivating clears the health state row and enqueues an immediate probe so
  the badge can't lie about an integration the user has just turned back on,
  and has the next sync read its calendars in full
  (`CalendarIntegrationActivationQueries.require_full_read/1`), as does a
  reconnect that reactivates (`reconnect_integration/2`).
  """
  @spec toggle_with_primary_rebalance(CalendarIntegrationSchema.t()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, any()}
  def toggle_with_primary_rebalance(%CalendarIntegrationSchema{} = integration) do
    integration
    |> transactional_toggle()
    |> maybe_mark_recovered()
  end

  @doc """
  Pauses an active integration on the system's behalf, because it can no
  longer be read: marks it (`Tymeslot.Integrations.Calendar.SystemPause`),
  leaving it active so that it goes on counting for availability, and when it
  was the user's primary calendar elects the next one (see
  `Tymeslot.Integrations.Calendar.PrimaryElection`), under the same lock as
  a user's own toggle.

  Acts on the row as it stands: one its owner has switched off is left as it
  is, and one written since `integration` was read, as by a reconnect or a
  toggle that held the lock, is `{:error, :changed}`, since the failures that
  led to the pause may be over.
  """
  @spec pause_integration(CalendarIntegrationSchema.t()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, :changed | :not_found | term()}
  def pause_integration(%CalendarIntegrationSchema{} = integration) do
    PrimaryElection.under_lock(integration.user_id, fn ->
      primary_id = PrimaryElection.stored_primary_id(integration.user_id)

      case mark_stored(integration) do
        {:ok, %{id: id, user_id: user_id} = paused} when id == primary_id ->
          PrimaryElection.elect_next(user_id, [id])
          paused

        {:ok, paused} ->
          paused

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  defp transactional_toggle(integration) do
    PrimaryElection.under_lock(integration.user_id, fn ->
      current_primary_id = PrimaryElection.stored_primary_id(integration.user_id)

      case toggle_stored(integration) do
        {:ok, updated} ->
          if updated.is_active,
            do: CalendarIntegrationActivationQueries.require_full_read(updated)

          maybe_rebalance_primary(updated, current_primary_id)
          updated

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  # Under the lock, the struct handed in may be older than the row: toggled
  # since, or deleted. Both act on the row as it stands.
  defp toggle_stored(integration) do
    case CalendarIntegrationQueries.reload(integration) do
      nil -> {:error, :not_found}
      stored -> CalendarIntegrationActivationQueries.toggle_active(stored)
    end
  end

  defp mark_stored(%{updated_at: read_at} = integration) do
    case CalendarIntegrationQueries.reload(integration) do
      nil ->
        {:error, :not_found}

      %{updated_at: ^read_at} = stored ->
        CalendarIntegrationActivationQueries.mark_paused_by_system(stored)

      _written_since ->
        {:error, :changed}
    end
  end

  # Marking recovery is deliberately outside the transaction above: it enqueues
  # an Oban probe, which must not be rolled back with the toggle if a later
  # step in the same transaction were ever added and failed.
  defp maybe_mark_recovered({:ok, %{is_active: true} = updated} = ok) do
    UserRecovery.mark_user_recovered(:calendar, updated.id)
    ok
  end

  defp maybe_mark_recovered(result), do: result

  @doc """
  Updates a calendar integration; see `IntegrationWrites.update/2`.
  """
  @spec update_calendar_integration(CalendarIntegrationSchema.t(), integration_attrs()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  defdelegate update_calendar_integration(integration, attrs),
    to: IntegrationWrites,
    as: :update

  @doc """
  Sets whether a subscription counts every event in its feed as busy, even
  those the feed marks free (`all_events_busy`; see `Ics.Provider`), for an
  integration already loaded for its owner. Only a subscription honours the
  flag, so any other connection is refused. The owner's cached availability
  is dropped, so the next booking page load already reflects the change.

  The owner reaches it through `OwnerActions.set_all_events_busy/3`, which
  charges their write budget first.
  """
  @spec put_all_events_busy(CalendarIntegrationSchema.t(), boolean()) ::
          {:ok, CalendarIntegrationSchema.t()}
          | {:error, :not_a_subscription | Ecto.Changeset.t()}
  def put_all_events_busy(%CalendarIntegrationSchema{} = integration, busy?)
      when is_boolean(busy?) do
    with :ok <- subscription_only(integration),
         {:ok, updated} <-
           CalendarIntegrationQueries.update(integration, %{all_events_busy: busy?}) do
      Availability.changed(updated.user_id)
      {:ok, updated}
    end
  end

  defp subscription_only(%{provider: provider}) do
    if ProviderConfig.subscription?(provider), do: :ok, else: {:error, :not_a_subscription}
  end

  @doc """
  Settles a booking write the calendar refused as unauthorised, and returns
  the reason the write failed with, which decides whether it is retried.

  `:unauthorized` when only the owner can help: Google or Outlook refused it
  for a grant that does not cover writing events (a connection granted only
  read access, say). Retrying cannot help, and the owner would otherwise never
  hear that bookings are missing from their calendar, so the integration the
  write went to is flagged (`WriteRefusal.flag/1`) and the owner emailed to
  reconnect it. Flagging also takes the integration out of booking, so later
  bookings go to another working calendar when there is one.

  `:access_refused` when it was refused for the same reason but no such email
  went out, because the flag stood already or could not be recorded, which is
  logged. The owner is asked to reconnect once per flag, so they do not hear
  of this event unless the caller tells them.

  `:former_calendar_refused` when Google or Outlook refused it for a calendar
  no new booking goes to (`Blocking.takes_new_bookings?/2`): one a booking
  was made in before the owner chose another. The calendars bookings do go to
  refused nothing, so the integration is not flagged and goes on taking them.
  Retrying cannot help here either; this one event is left as it was.

  `:login_refused` when the calendar signs in with a password
  (`Families.password_login?/1`). Its server may accept the same login
  minutes later, so the write is worth retrying, and it neither flags the
  integration nor counts towards flagging it: its retries fit into one short
  outage. The sync worker, which reads with the same password, decides
  whether the login is gone (`Tymeslot.Workers.PasswordRejection`).

  `sent_to` is where the write went, as the failed create names it; an update
  or delete goes to the integration and calendar its meeting recorded, which
  `settle_refused_write/1` settles against. Neither is resolved again: an
  integration flagged already takes no bookings, so resolving would answer
  another one, which refused nothing.
  """
  @spec settle_refused_write(MeetingSchema.t(), WriteRefusal.sent_to()) ::
          write_refusal()
  def settle_refused_write(%MeetingSchema{organizer_user_id: user_id}, %{
        integration_id: integration_id,
        calendar_id: calendar_id
      }) do
    with true <- is_integer(integration_id) and is_integer(user_id),
         {:ok, integration} <-
           IntegrationLookup.fetch_integration_for_user(integration_id, user_id) do
      cond do
        integration.provider |> ProviderConfig.family_of() |> Families.password_login?() ->
          login_refused(integration)

        Blocking.takes_new_bookings?(integration, calendar_id) ->
          integration |> writing_to(calendar_id) |> flag_write_unauthorized()

        true ->
          former_calendar_refused(integration)
      end
    else
      _gone -> :unauthorized
    end
  end

  @doc """
  Settles a refused update or delete of the meeting's event, sent to the
  calendar it recorded; see `settle_refused_write/2`.
  """
  @spec settle_refused_write(MeetingSchema.t()) :: write_refusal()
  def settle_refused_write(%MeetingSchema{} = meeting) do
    settle_refused_write(meeting, %{
      integration_id: meeting.calendar_integration_id,
      calendar_id: meeting.calendar_path
    })
  end

  defp writing_to(integration, nil), do: integration

  defp writing_to(integration, calendar_id),
    do: BookingIntegrationResolver.booking_into(integration, calendar_id)

  defp login_refused(integration) do
    Logger.warning("Calendar server refused the login of a booking write; will retry",
      calendar_integration_id: integration.id,
      provider: integration.provider
    )

    :login_refused
  end

  defp former_calendar_refused(integration) do
    Logger.warning(
      "A calendar no longer booked into refused a booking write; event left as it was",
      calendar_integration_id: integration.id,
      provider: integration.provider
    )

    :former_calendar_refused
  end

  defp flag_write_unauthorized(integration) do
    case WriteRefusal.flag(integration) do
      {:ok, _flagged, :new_flag} ->
        Logger.warning(
          "Calendar refused a booking write as unauthorised; flagged for reconnection",
          calendar_integration_id: integration.id
        )

        :unauthorized

      {:ok, _flagged, :already_flagged} ->
        Logger.warning(
          "Calendar refused a booking write as unauthorised; still waiting for reconnection",
          calendar_integration_id: integration.id
        )

        :access_refused

      # The missing row is already logged (`ReauthHandling.raise_flag/4`), and
      # nobody has the calendar connected any more.
      {:error, :not_found} ->
        :unauthorized

      {:error, reason} ->
        Logger.error("Failed to flag calendar integration after an unauthorised write",
          calendar_integration_id: integration.id,
          error: reason
        )

        :access_refused
    end
  end

  defp maybe_rebalance_primary(%{is_active: false, id: id, user_id: uid}, current_primary_id)
       when current_primary_id == id do
    PrimaryElection.elect_next(uid, [id])
    :ok
  end

  defp maybe_rebalance_primary(%{is_active: true} = updated, _current_primary_id) do
    PrimaryElection.adopt_if_vacant(updated)
    :ok
  end

  defp maybe_rebalance_primary(_updated, _current_primary_id), do: :ok

  @doc """
  Writes the tokens an OAuth reconnect has just proved and activates the
  integration, then adopts it as the user's primary calendar when they have
  no active one, all under the primary lock, so every activation is decided
  there (see `Tymeslot.Integrations.Calendar.PrimaryElection`).

  Acts on the row as it stands. Reactivating a paused row is refused with
  `{:error, :duplicate_account}` when another active integration already uses
  the same account, as switching it back on would be. Call it after the
  provider round trip, never around one, so the lock is not held across HTTP.

  One that never recorded its account may be reconnected to another, which has
  none of the events of its bookings, so they are no longer taken as seen
  (`ExternalCalendar.forget_events_seen/1`). The changeset forgets the sync
  position and push channel of the old account, and the jobs queued for it are
  discarded (`Tymeslot.Workers.CalendarSyncJob.other_account?/2`).
  """
  @spec reconnect_integration(CalendarIntegrationSchema.t(), integration_attrs()) ::
          {:ok, CalendarIntegrationSchema.t()}
          | {:error, :not_found | :duplicate_account | Ecto.Changeset.t()}
  def reconnect_integration(%CalendarIntegrationSchema{} = integration, attrs) do
    PrimaryElection.under_lock(integration.user_id, fn ->
      with {:ok, stored} <- stored_for_reconnect(integration),
           :ok <- reactivation_allowed(stored, attrs),
           {:ok, updated} <- IntegrationWrites.update(stored, attrs) do
        if updated.is_active and not stored.is_active,
          do: CalendarIntegrationActivationQueries.require_full_read(updated)

        if is_nil(stored.provider_account_id) and is_binary(updated.provider_account_id),
          do: ExternalCalendar.forget_events_seen(updated.id)

        if updated.is_active, do: PrimaryElection.adopt_if_vacant(updated)
        updated
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # Decrypted when it can be, so the reconnected struct still carries any
  # credential the provider did not send again; as stored when it cannot,
  # since a reconnect is how an unreadable integration is repaired.
  defp stored_for_reconnect(%{id: id}) do
    case CalendarIntegrationQueries.get(id) do
      {:ok, integration} -> {:ok, integration}
      {:error, :requires_reencryption, stored} -> {:ok, stored}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  defp reactivation_allowed(%{is_active: false} = stored, %{is_active: true}),
    do: CalendarIntegrationActivationQueries.check_reactivation_conflict(stored)

  defp reactivation_allowed(_stored, _attrs), do: :ok
end
