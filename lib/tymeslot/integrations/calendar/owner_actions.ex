defmodule Tymeslot.Integrations.Calendar.OwnerActions do
  @moduledoc """
  The changes an organiser makes to one of their own connected calendars from
  the dashboard: switching it on or off, renaming it, recolouring it, ticking
  its calendars and choosing which of them block availability, choosing the
  calendar bookings go to by default, letting a subscription count every
  event as busy, changing the other people's mailboxes an Exchange login
  lists, refreshing it, retrying the changes its server kept refusing,
  dismissing the notice about calendars its server stopped listing, and
  deleting it.

  Every function takes the acting user's id and the integration's id. It
  charges the user's budget first, then loads the integration scoped to that
  user, so an id forged in the browser reaches `{:error, :not_found}` rather
  than another organiser's calendar, and no caller can skip the budget. Only
  `set_integration_active/3` loads first, as asking for the state already
  stored writes nothing and costs nothing. A refused budget is
  `{:error, {:rate_limited, message}}`, the message ready to show, as for
  creating a calendar.

  An integration whose stored credentials no longer decrypt takes every
  change that is only Tymeslot's own: its owner can still switch it off, so
  that it stops blocking their availability. Only the calendar bookings go to
  cannot be chosen on it, as on any awaiting reconnection. What needs the
  credentials, a retry or a change of an Exchange login's mailboxes, answers
  `{:error, message}` with what the owner should do, and flags it for
  reconnection unless only a missing encryption key keeps them from being
  read (`ReauthHandling.flag_unreadable/2`).

  Each kind of change has its own budget, so that setting one kind up cannot
  lock the owner out of another: the integration write budget, shared with
  creating a connection, for switching a connection on or off, deleting it,
  the calendar bookings go to by default and what a subscription counts as
  busy; the selection budget for which of
  its calendars are used and block, a local setting changed one calendar at
  a time; the looser appearance budget for name and colour and for
  dismissing a notice; and the refresh budget for whatever calls the
  provider. That is a refresh, a retry of stuck changes (it asks for a sync),
  changing an Exchange login's mailboxes (it rediscovers the calendars as a
  refresh does), and a selection change or a default booking calendar that
  makes another person's mailbox block, which asks for a sync of that
  mailbox. The sync asked for when a connection is switched on is the
  exception: it is part of that change, on the write budget alone.

  Switching off a Google calendar, or having it stop blocking, can ask for a
  sync too (`Google.CopyHandover`), on the selection budget alone: an owner
  switching off one calendar after another must not be refused part-way, and
  the requests fold into the one sync job an integration has.
  """

  alias Tymeslot.Contacts
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.BookingCalendars
  alias Tymeslot.Integrations.Calendar.CalDAV.OfflineQueue
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarSelectionQueries
  alias Tymeslot.Integrations.Calendar.Deletion
  alias Tymeslot.Integrations.Calendar.Discovery
  alias Tymeslot.Integrations.Calendar.Exchange.DelegatedMailboxUpdate
  alias Tymeslot.Integrations.Calendar.IntegrationLookup
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Calendar.Orchestration.Workflows
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.SyncSchedule
  alias Tymeslot.Integrations.Calendar.SystemPause
  alias Tymeslot.Integrations.Shared.InputValidators
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Workers.SyncIcsCalendarWorker

  require Logger

  @type refusal :: {:rate_limited, String.t()} | :not_found
  @type integration :: CalendarIntegrationSchema.t()

  # The rate limit each kind of owner action is charged to.
  @limits %{
    write: :integration_write,
    appearance: :integration_appearance,
    selection: :calendar_selection,
    refresh: :calendar_refresh
  }

  # One refresh-all reaches every active calendar's provider, so the fan-out
  # is bounded, and a provider that hangs is cut off rather than holding the
  # rest of the answer.
  @refresh_concurrency 5
  @refresh_timeout_ms 30_000

  @doc """
  Switches an integration on or off, handing the primary calendar on when
  needed (see `Calendar.Management.toggle_with_primary_rebalance/1`).

  One switched on is synced at once, since its cached events date from
  before it was switched off, or are gone (`CalendarCachePruneWorker`).
  """
  @spec toggle_integration(pos_integer(), pos_integer()) ::
          {:ok, integration()} | {:error, refusal() | :duplicate_account | term()}
  def toggle_integration(user_id, integration_id) do
    with_owned(user_id, integration_id, :write, fn integration ->
      with {:ok, toggled} <- Management.toggle_with_primary_rebalance(integration) do
        if toggled.is_active,
          do: sync_changed(toggled, "Calendar switched on, but its sync could not be requested")

        {:ok, toggled}
      end
    end)
  end

  @doc """
  Switches an integration on or off as asked, through `toggle_integration/2`.
  One already in that state is returned as it is: nothing changes, and no
  budget is charged.
  """
  @spec set_integration_active(pos_integer(), pos_integer(), boolean()) ::
          {:ok, integration()} | {:error, refusal() | :duplicate_account | term()}
  def set_integration_active(user_id, integration_id, active?) when is_boolean(active?) do
    case IntegrationLookup.fetch_stored_integration_for_user(integration_id, user_id) do
      {:ok, %{is_active: ^active?} = integration} -> {:ok, integration}
      {:ok, _other_state} -> toggle_integration(user_id, integration_id)
      error -> error
    end
  end

  @doc """
  Renames an integration to a name a person typed.

  Sanitises and length-checks it exactly as the connection form does, so a
  rename cannot store a name that could not have been created. The
  `{:error, %{name: message}}` shape is the validator's, and carries a message
  already translated for display.
  """
  @spec rename_integration(pos_integer(), pos_integer(), term(), map()) ::
          {:ok, integration()} | {:error, refusal() | Ecto.Changeset.t() | %{name: String.t()}}
  def rename_integration(user_id, integration_id, name, metadata) do
    with_owned(user_id, integration_id, :appearance, fn integration ->
      with {:ok, sanitised} <- InputValidators.validate_integration_name(name, metadata) do
        Management.update_calendar_integration(integration, %{name: sanitised})
      end
    end)
  end

  @doc """
  Sets the colour an integration's events are painted in, or clears it with
  `nil`. Nothing but the colour can be written this way.
  """
  @spec set_integration_colour(pos_integer(), pos_integer(), String.t() | nil) ::
          {:ok, integration()} | {:error, refusal() | Ecto.Changeset.t()}
  def set_integration_colour(user_id, integration_id, colour) do
    with_owned(user_id, integration_id, :appearance, fn integration ->
      Management.update_calendar_integration(integration, %{colour: colour})
    end)
  end

  @doc """
  Sets whether one of an integration's calendars is used, and whether it
  blocks availability, in one change (see `Blocking.set_state/3`).
  """
  @spec set_calendar_state(pos_integer(), pos_integer(), String.t() | integer(), Blocking.state()) ::
          {:ok, integration()}
          | {:error, refusal() | :booking_calendar | :free_busy_only | term()}
  def set_calendar_state(user_id, integration_id, calendar_id, state) do
    change_selection(
      user_id,
      integration_id,
      calendar_id,
      {:state, state},
      &Blocking.set_state(&1, calendar_id, state)
    )
  end

  @doc """
  Sets whether a subscription counts every event in its feed as busy, also
  those the feed marks free (see `Calendar.Management.put_all_events_busy/2`).
  Any other connection is refused with `{:error, :not_a_subscription}`.

  A feed set not to block has nothing for the setting to act on, so it is
  refused with `{:error, :feed_does_not_block}` and kept as it was, to apply
  again once the feed blocks. A subscription without a calendar list has no
  blocking choice and blocks as it always did, so it may set it.
  """
  @spec set_all_events_busy(pos_integer(), pos_integer(), boolean()) ::
          {:ok, integration()}
          | {:error, refusal() | :not_a_subscription | :feed_does_not_block | Ecto.Changeset.t()}
  def set_all_events_busy(user_id, integration_id, busy?) when is_boolean(busy?) do
    with_owned(user_id, integration_id, :write, fn integration ->
      with :ok <- feed_blocks(integration),
           do: Management.put_all_events_busy(integration, busy?)
    end)
  end

  @doc """
  Sets whether a connection's address books suggest contacts
  (`use_for_contacts`, see `Tymeslot.Contacts`). A connection whose server
  keeps no address books beside its calendars is refused with
  `{:error, :contacts_not_supported}`. Where its address books are is
  forgotten either way, so turning it back on finds them afresh.
  """
  @spec set_use_for_contacts(pos_integer(), pos_integer(), boolean()) ::
          {:ok, integration()}
          | {:error, refusal() | :contacts_not_supported | Ecto.Changeset.t()}
  def set_use_for_contacts(user_id, integration_id, enabled?) when is_boolean(enabled?) do
    with_owned(user_id, integration_id, :write, fn integration ->
      if Contacts.supported_provider?(integration.provider) do
        with {:ok, updated} <-
               CalendarIntegrationQueries.update(integration, %{use_for_contacts: enabled?}) do
          if enabled?, do: Contacts.sync_soon(updated.id), else: Contacts.drop(updated.id)
          {:ok, updated}
        end
      else
        {:error, :contacts_not_supported}
      end
    end)
  end

  defp feed_blocks(%{calendar_list: [feed | _rest]}) do
    case CalendarEntry.normalize(feed) do
      %CalendarEntry{blocks_availability: false} -> {:error, :feed_does_not_block}
      %CalendarEntry{} -> :ok
    end
  end

  defp feed_blocks(_integration), do: :ok

  @doc """
  Sets whether one of an integration's calendars is shown, leaving whether
  it blocks as it is (see `Blocking.set_shown/3`).
  """
  @spec set_calendar_shown(pos_integer(), pos_integer(), String.t() | integer(), boolean()) ::
          {:ok, integration()} | {:error, refusal() | term()}
  def set_calendar_shown(user_id, integration_id, calendar_id, shown?) do
    with_owned(user_id, integration_id, :selection, &Blocking.set_shown(&1, calendar_id, shown?))
  end

  @doc """
  Sets whether one of an integration's calendars blocks availability (see
  `Blocking.set/3`). `{:error, :booking_calendar}` when asked to make a
  calendar bookings go to show only.
  """
  @spec set_calendar_blocking(pos_integer(), pos_integer(), String.t() | integer(), boolean()) ::
          {:ok, integration()} | {:error, refusal() | :booking_calendar | term()}
  def set_calendar_blocking(user_id, integration_id, calendar_id, blocks?) do
    change_selection(
      user_id,
      integration_id,
      calendar_id,
      {:blocks, blocks?},
      &Blocking.set(&1, calendar_id, blocks?)
    )
  end

  # A change that makes a calendar of another person's mailbox block asks for
  # a sync of that mailbox (`Blocking.reads_mailbox?/3`), which reaches its
  # server, so it draws on the refresh budget as well as the selection one.
  defp change_selection(user_id, integration_id, calendar_id, change, write) do
    with_owned(user_id, integration_id, :selection, fn integration ->
      with :ok <- charge_mailbox_read(integration, calendar_id, change, user_id),
           do: write.(integration)
    end)
  end

  defp charge_mailbox_read(integration, calendar_id, change, user_id) do
    if Blocking.reads_mailbox?(integration, calendar_id, change),
      do: charge(:refresh, user_id),
      else: :ok
  end

  @doc """
  Makes one of an integration's calendars the one its bookings go to when a
  meeting type names none (see `Blocking.choose_default_booking_calendar/2`).
  `{:error, :not_bookable}` for a calendar that cannot take bookings, and for
  any calendar of an integration whose default is not the owner's to choose
  (`BookingCalendars.default_choosable?/2`).

  It draws on the integration write budget, as it changes where bookings are
  written, and on the refresh budget as well when it makes another person's
  mailbox block, as a selection change does.
  """
  @spec set_default_booking_calendar(pos_integer(), pos_integer(), String.t()) ::
          {:ok, integration()} | {:error, refusal() | :not_bookable | term()}
  def set_default_booking_calendar(user_id, integration_id, calendar_id) do
    with_owned(user_id, integration_id, :write, fn integration ->
      with :ok <- default_choosable(integration, user_id),
           :ok <- charge_mailbox_read(integration, calendar_id, {:blocks, true}, user_id),
           do: Blocking.choose_default_booking_calendar(integration, calendar_id)
    end)
  end

  defp default_choosable(%{id: id}, user_id) do
    if BookingCalendars.default_choosable?(user_id, id), do: :ok, else: {:error, :not_bookable}
  end

  @doc """
  Replaces the other people's mailboxes an Exchange integration lists, and
  its calendars with those the new list discovers; nothing is stored when the
  server refuses a mailbox (see `Exchange.DelegatedMailboxUpdate`).
  """
  @spec update_exchange_delegated_mailboxes(pos_integer(), pos_integer(), [String.t()]) ::
          {:ok, integration()}
          | {:error, refusal() | :not_exchange | Ecto.Changeset.t() | term()}
  def update_exchange_delegated_mailboxes(user_id, integration_id, addresses) do
    with_readable(
      user_id,
      integration_id,
      :refresh,
      &DelegatedMailboxUpdate.update(&1, addresses)
    )
  end

  @doc """
  Refreshes every active integration of the user but those paused by the
  system, charging the refresh budget once. Answers each integration's name
  with `:ok` or `{:error, reason}`, in the order they are listed; one that
  does not answer in time is `{:error, :timeout}`.
  """
  @spec refresh_all_integrations(pos_integer()) ::
          {:ok, [{String.t(), :ok | {:error, term()}}]} | {:error, {:rate_limited, String.t()}}
  def refresh_all_integrations(user_id) do
    with :ok <- charge(:refresh, user_id) do
      active =
        user_id
        |> Management.list_calendar_integrations()
        |> Enum.filter(&(&1.is_active and not SystemPause.paused?(&1)))

      results =
        Tymeslot.TaskSupervisor
        |> Tasks.async_stream_nolink(active, &refresh/1,
          max_concurrency: @refresh_concurrency,
          timeout: @refresh_timeout_ms,
          on_timeout: :kill_task
        )
        |> Enum.zip_with(active, fn result, integration ->
          {integration.name, refresh_outcome(result)}
        end)

      {:ok, results}
    end
  end

  @doc """
  Deletes an integration, handing the primary calendar on when it was the
  primary (see `Tymeslot.Integrations.Calendar.Deletion`).
  """
  @spec delete_integration(pos_integer(), pos_integer()) ::
          {:ok, term()} | {:error, {:rate_limited, String.t()} | :not_found | term()}
  def delete_integration(user_id, integration_id) do
    with :ok <- charge(:write, user_id) do
      Deletion.delete_with_primary_reassignment(user_id, integration_id)
    end
  end

  # A subscription has no discoverable calendar list to refresh (discovery
  # returns the same synthetic entry every time), so refreshing one re-fetches
  # the feed instead, through the same worker the scheduled sync sweep uses; a
  # refresh already queued for it counts as success. Every other provider
  # that discovers calendars re-runs discovery, merges the result into the
  # selection, and then asks for a sync, since an owner who refreshes expects
  # the events too, not only the list of calendars; the one charge to the
  # refresh budget covers both. One with a fixed calendar list (the debug
  # provider) has nothing to rediscover, so it is only synced.
  #
  # This asks about the feed family specifically, not about read-only
  # providers: `ics_url` is the only read-only provider left, but the two
  # questions are different and need not stay in step. An Exchange mailbox
  # discovers real folders and has no feed to re-fetch, so it belongs on the
  # discovery path with every other credentialed provider.
  defp refresh(%CalendarIntegrationSchema{provider: provider} = integration) do
    cond do
      ProviderConfig.subscription?(provider) ->
        with {:ok, _outcome} <- SyncIcsCalendarWorker.enqueue(integration.id),
             do: {:ok, :feed_sync_enqueued}

      Discovery.discovers_calendars?(integration) ->
        with {:ok, updated} <- Workflows.update_integration_with_discovery(integration) do
          sync_changed(
            updated,
            "Calendars rediscovered, but their sync could not be requested"
          )

          {:ok, :calendars_rediscovered}
        end

      true ->
        with {:ok, _job} <- SyncSchedule.request_sync(integration), do: {:ok, :sync_requested}
    end
  end

  # The owner's change is already stored by now, so a sync that cannot be
  # requested does not turn it into a failure: the scheduled sweep brings the
  # events up to date.
  defp sync_changed(integration, failure_message) do
    case SyncSchedule.request_sync(integration) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning(failure_message,
          integration_id: integration.id,
          provider: integration.provider,
          reason: LogFormat.reason(reason)
        )
    end
  end

  @doc """
  Puts the integration's stuck changes (those the offline queue stopped
  replaying, see `OfflineQueue.stuck_changes/1`) back in the queue and asks
  for a sync to replay them. Answers how many changes were retried.
  """
  @spec retry_stuck_changes(pos_integer(), pos_integer()) ::
          {:ok, non_neg_integer()} | {:error, refusal() | term()}
  def retry_stuck_changes(user_id, integration_id) do
    with_readable(user_id, integration_id, :refresh, fn integration ->
      released = OfflineQueue.release_stuck(integration.id)

      with {:ok, _job} <- SyncSchedule.request_sync(integration), do: {:ok, released}
    end)
  end

  @doc """
  Dismisses the notice about calendars the server stopped listing, for the
  entries in `shown_ids`: those the owner was shown. One recorded after the
  notice was rendered stays, so the owner sees it before it can go.
  """
  @spec dismiss_removed_calendars(pos_integer(), pos_integer(), [String.t()]) ::
          {:ok, boolean()} | {:error, refusal() | Ecto.Changeset.t()}
  def dismiss_removed_calendars(user_id, integration_id, shown_ids) do
    with_owned(user_id, integration_id, :appearance, fn integration ->
      CalendarSelectionQueries.dismiss_removed_calendars(integration, shown_ids)
    end)
  end

  defp refresh_outcome({:ok, {:ok, _done}}), do: :ok
  defp refresh_outcome({:ok, {:error, reason}}), do: {:error, reason}
  defp refresh_outcome({:exit, :timeout}), do: {:error, :timeout}
  defp refresh_outcome({:exit, reason}), do: {:error, {:exit, reason}}

  defp with_owned(user_id, integration_id, bucket, fun) do
    with :ok <- charge(bucket, user_id),
         {:ok, integration} <-
           IntegrationLookup.fetch_stored_integration_for_user(integration_id, user_id) do
      fun.(integration)
    end
  end

  # For a change that signs in to the provider.
  defp with_readable(user_id, integration_id, bucket, fun) do
    with_owned(user_id, integration_id, bucket, fn integration ->
      case CalendarIntegrationSchema.decryption_status(integration) do
        :ok -> fun.(integration)
        :requires_reencryption -> {:error, ReauthHandling.flag_unreadable(:calendar, integration)}
      end
    end)
  end

  defp charge(bucket, user_id) do
    case RateLimiter.check(Map.fetch!(@limits, bucket), user_id) do
      :ok -> :ok
      {:error, :rate_limited, message} -> {:error, {:rate_limited, message}}
      # Not a user any row could belong to.
      {:error, :invalid_user_id} -> {:error, :not_found}
    end
  end
end
