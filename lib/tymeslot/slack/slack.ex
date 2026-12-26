defmodule Tymeslot.Slack do
  @moduledoc """
  Context module for Slack integration management and delivery.

  Public boundary for the Slack feature — controllers, LiveViews, and workers
  must call into this module rather than reaching into queries, schemas or the
  HTTP client directly.

  An integration posts each booking's attendee details to a Slack channel, so
  connecting one (starting the app install, or saving an integration) and
  changing where an existing one posts (a new webhook URL, or a different
  channel, the first one picked after an install or a disconnect included)
  need a recent sign-in: the acting browser's session token as the
  `:session_token` option (`Tymeslot.Auth.RecentAuth`), refused with
  `{:error, :reauthentication_required}` otherwise. Finishing an install
  started that way, resubmitting the same channel or URL, renaming, toggling,
  testing, disconnecting and deleting need none.
  """

  @behaviour Tymeslot.Notifications.Channel
  @behaviour Tymeslot.Security.EncryptedStorage

  require Logger

  alias Ecto.Changeset
  alias Tymeslot.AppEnv
  alias Tymeslot.Auth
  alias Tymeslot.Features
  alias Tymeslot.Meetings.SeatView
  alias Tymeslot.Notifications.Channel
  alias Tymeslot.Notifications.ChannelSwitchOff
  alias Tymeslot.Notifications.EventOptions
  alias Tymeslot.Notifications.FailureLimit
  alias Tymeslot.Notifications.Telemetry

  alias Tymeslot.Slack.{
    AccountCleanup,
    API,
    DisableReason,
    ErrorMessages,
    Install,
    MessageBuilder,
    OAuth,
    SlackIntegrationSchema,
    SlackQueries
  }

  alias Tymeslot.Workers.SlackWorker

  @impl Tymeslot.Security.EncryptedStorage
  def encrypted_storage,
    do:
      {SlackIntegrationSchema.__schema__(:source),
       SlackIntegrationSchema.encrypted_credential_fields()}

  # ============================================================================
  # CRUD Operations
  # ============================================================================

  @spec list_integrations(integer()) :: [SlackIntegrationSchema.t()]
  def list_integrations(user_id) do
    SlackQueries.list_integrations(user_id)
  end

  @spec get_integration(integer(), integer()) ::
          {:ok, SlackIntegrationSchema.t()} | {:error, :not_found}
  def get_integration(id, user_id) do
    SlackQueries.get_integration(id, user_id)
  end

  @doc """
  Revokes the bot token of every Slack workspace the user connected, for an
  account being deleted (see `Tymeslot.Slack.AccountCleanup`).
  """
  @spec revoke_tokens_for_user(integer()) :: :ok
  defdelegate revoke_tokens_for_user(user_id), to: AccountCleanup, as: :run

  @doc """
  Saves a new integration for `user_id`. Needs a recent sign-in
  (`opts[:session_token]`, see the moduledoc).
  """
  @spec create_integration(integer(), map(), keyword()) ::
          {:ok, SlackIntegrationSchema.t()}
          | {:error,
             Ecto.Changeset.t()
             | :insufficient_plan
             | :feature_access_checker_failed
             | :feature_disabled
             | :reauthentication_required}
  def create_integration(user_id, attrs, opts \\ []) do
    if slack_enabled?() do
      with :ok <- Features.check_access(user_id, :automations_allowed),
           :ok <- Auth.require_recent_authentication(user_id, opts[:session_token]) do
        attrs
        |> Map.put(:user_id, user_id)
        |> SlackQueries.create_integration()
        |> report_created()
      end
    else
      {:error, :feature_disabled}
    end
  end

  @doc """
  Creates an integration that posts through a pasted Incoming Webhook URL.
  Needs a recent sign-in (`opts[:session_token]`, see the moduledoc).
  """
  @spec create_webhook_integration(integer(), map(), keyword()) ::
          {:ok, SlackIntegrationSchema.t()}
          | {:error,
             Ecto.Changeset.t()
             | :insufficient_plan
             | :feature_access_checker_failed
             | :feature_disabled
             | :reauthentication_required}
  def create_webhook_integration(user_id, attrs, opts \\ []) do
    create_integration(user_id, Map.put(attrs, :app_mode, :webhook_url), opts)
  end

  @doc """
  Saves the organiser's edits to `integration`. A new webhook URL or channel
  needs a recent sign-in (`opts[:session_token]`, see the moduledoc).
  """
  @spec update_integration(SlackIntegrationSchema.t(), map(), keyword()) ::
          {:ok, SlackIntegrationSchema.t()}
          | {:error,
             Ecto.Changeset.t()
             | :insufficient_plan
             | :feature_access_checker_failed
             | :reauthentication_required}
  def update_integration(integration, attrs, opts \\ []) do
    with :ok <- Features.check_access(integration.user_id, :automations_allowed),
         :ok <- require_recent_auth_for_new_destination(integration, attrs, opts) do
      SlackQueries.update_integration(integration, attrs)
    end
  end

  defp require_recent_auth_for_new_destination(integration, attrs, opts) do
    if new_channel?(integration, attrs) or new_webhook_url?(integration, attrs),
      do: Auth.require_recent_authentication(integration.user_id, opts[:session_token]),
      else: :ok
  end

  # Cast as the save casts it, so the channel given unchanged is no change.
  # Only the id says where messages go; the name is how it is shown.
  defp new_channel?(integration, attrs),
    do: integration |> Changeset.cast(attrs, [:channel_id]) |> Changeset.changed?(:channel_id)

  # Cast as the save casts it. The loaded row carries no plaintext URL, so the
  # given one is compared with the decrypted stored one.
  defp new_webhook_url?(integration, attrs) do
    case integration
         |> Changeset.cast(attrs, [:webhook_url])
         |> Changeset.fetch_change(:webhook_url) do
      {:ok, url} -> url != SlackIntegrationSchema.webhook_url(integration)
      :error -> false
    end
  end

  @spec delete_integration(SlackIntegrationSchema.t()) ::
          {:ok, SlackIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def delete_integration(integration) do
    with {:ok, _deleted} = result <- SlackQueries.delete_integration(integration) do
      Telemetry.channel_changed(:slack, :removed)
      result
    end
  end

  @doc """
  Pauses or resumes an integration. One already in the state asked for is
  returned as it is, with nothing written or reported.
  """
  @spec set_integration_active(SlackIntegrationSchema.t(), boolean()) ::
          {:ok, SlackIntegrationSchema.t()}
          | {:error, Ecto.Changeset.t() | Features.access_error() | :invalid_state}
  def set_integration_active(%SlackIntegrationSchema{is_active: active?} = integration, active?),
    do: {:ok, integration}

  def set_integration_active(%SlackIntegrationSchema{} = integration, active?) do
    status = SlackIntegrationSchema.status(integration)

    if status in [:active, :paused] do
      with :ok <- Features.check_access(integration.user_id, :automations_allowed),
           do: integration |> SlackQueries.set_active(active?) |> report_state()
    else
      {:error, :invalid_state}
    end
  end

  @spec reenable_integration(SlackIntegrationSchema.t()) ::
          {:ok, SlackIntegrationSchema.t()}
          | {:error, Ecto.Changeset.t() | Features.access_error()}
  def reenable_integration(integration) do
    with :ok <- Features.check_access(integration.user_id, :automations_allowed),
         do: integration |> SlackQueries.enable_integration() |> report_state()
  end

  defp report_state({:ok, %SlackIntegrationSchema{} = integration} = result) do
    Telemetry.channel_status(:slack, SlackIntegrationSchema.status(integration))
    result
  end

  defp report_state(result), do: result

  # A new integration is connected once it can send; one that is still waiting
  # for its channel, or created switched off, is not yet.
  defp report_created({:ok, %SlackIntegrationSchema{} = integration} = result) do
    if SlackIntegrationSchema.status(integration) == :active,
      do: report_state(result),
      else: result
  end

  defp report_created(result), do: result

  # ============================================================================
  # OAuth flow
  # ============================================================================

  @doc """
  The Slack authorize URL that starts installing the app for `user_id`; see
  `Tymeslot.Slack.Install.initiate_oauth/2`. Needs a recent sign-in
  (`opts[:session_token]`, see the moduledoc).
  """
  @spec initiate_oauth(integer(), keyword()) ::
          {:ok, String.t()}
          | {:error,
             :oauth_unavailable
             | :reauthentication_required
             | Features.access_error()}
  defdelegate initiate_oauth(user_id, opts), to: Install

  @doc "The URL Slack redirects back to once the user has approved the install."
  @spec oauth_redirect_uri() :: String.t()
  defdelegate oauth_redirect_uri, to: Install, as: :redirect_uri

  @doc """
  Persists a partial OAuth-completed integration record; see
  `Tymeslot.Slack.Install.complete_oauth/2`.
  """
  @spec complete_oauth(integer(), OAuth.install()) ::
          {:ok, SlackIntegrationSchema.t()}
          | {:error,
             Ecto.Changeset.t()
             | :insufficient_plan
             | :feature_access_checker_failed
             | :feature_disabled}
  defdelegate complete_oauth(user_id, install), to: Install

  @doc """
  Completes the OAuth flow Slack redirected back with; see
  `Tymeslot.Slack.Install.complete_oauth_callback/4`.

  Returns tagged errors for every refusal, never raises.
  """
  @spec complete_oauth_callback(integer(), String.t(), String.t(), String.t()) ::
          {:ok, SlackIntegrationSchema.t()}
          | {:error,
             :oauth_unavailable
             | :invalid_state
             | :expired_state
             | :user_mismatch
             | term()}
  defdelegate complete_oauth_callback(user_id, code, state, redirect_uri), to: Install

  @doc """
  Sets the channel on a pending integration, transitioning it to `:active`.
  A channel other than the stored one needs a recent sign-in
  (`opts[:session_token]`, see the moduledoc).
  """
  @spec set_channel(SlackIntegrationSchema.t(), map(), keyword()) ::
          {:ok, SlackIntegrationSchema.t()}
          | {:error,
             Ecto.Changeset.t()
             | :insufficient_plan
             | :feature_access_checker_failed
             | :reauthentication_required}
  def set_channel(%SlackIntegrationSchema{} = integration, attrs, opts \\ []) do
    with :ok <- Features.check_access(integration.user_id, :automations_allowed),
         :ok <- require_recent_auth_for_new_destination(integration, attrs, opts),
         do: set_channel_and_report(integration, attrs)
  end

  # Picking the channel is what connects a pending integration; moving an
  # active one to another channel changes nothing about its state.
  defp set_channel_and_report(integration, attrs) do
    result = SlackQueries.set_channel(integration, attrs)

    if SlackIntegrationSchema.status(integration) == :pending_oauth,
      do: report_state(result),
      else: result
  end

  @doc """
  Clears the channel on an OAuth integration, demoting it back to
  `:pending_oauth`. The bot token and workspace info are preserved so the
  user can pick a new channel without redoing OAuth.
  """
  @spec disconnect(SlackIntegrationSchema.t()) ::
          {:ok, SlackIntegrationSchema.t()}
          | {:error, Ecto.Changeset.t() | :insufficient_plan | :feature_access_checker_failed}
  def disconnect(%SlackIntegrationSchema{} = integration) do
    with {:ok, _disconnected} = result <- SlackQueries.disconnect(integration) do
      if sending?(integration), do: Telemetry.channel_changed(:slack, :disabled)
      result
    end
  end

  @doc """
  Lists channels the bot can post to, paginated transparently across
  `conversations.list` cursor responses.

  Returns a flat list of `%{id, name, is_private}` maps.
  """
  @spec list_channels(SlackIntegrationSchema.t()) ::
          {:ok, [%{id: String.t(), name: String.t(), is_private: boolean()}]}
          | {:error, term()}
  def list_channels(%SlackIntegrationSchema{} = integration) do
    with :ok <- Features.check_access(integration.user_id, :automations_allowed),
         {:ok, token} <- resolve_bot_token(integration) do
      fetch_all_channels(token, nil, [])
    end
  end

  defp fetch_all_channels(token, cursor, acc) do
    case API.list_conversations(token, cursor: cursor) do
      {:ok, body} ->
        channels = Enum.map(Map.get(body, "channels", []), &channel_summary/1)
        next_cursor = get_in(body, ["response_metadata", "next_cursor"])

        case next_cursor do
          empty when empty in [nil, ""] -> {:ok, acc ++ channels}
          cursor -> fetch_all_channels(token, cursor, acc ++ channels)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp channel_summary(%{"id" => id, "name" => name} = ch) do
    %{id: id, name: name, is_private: Map.get(ch, "is_private", false)}
  end

  # ============================================================================
  # Testing
  # ============================================================================

  @doc """
  Sends a single test message to the integration's channel and returns
  `:ok | {:error, reason}`. Used by the "Send test message" button in the UI.
  Refused, sending nothing, while the owner's plan doesn't include
  automations.
  """
  @spec test_integration(SlackIntegrationSchema.t()) :: :ok | {:error, term()}
  def test_integration(%SlackIntegrationSchema{} = integration) do
    with :ok <- Features.check_access(integration.user_id, :automations_allowed) do
      case integration.app_mode do
        :oauth -> send_test_via_oauth(integration)
        :webhook_url -> send_test_via_webhook(integration)
        other -> {:error, {:unknown_mode, other}}
      end
    end
  end

  defp send_test_via_oauth(integration) do
    with {:ok, token} <- resolve_bot_token(integration),
         {:ok, _body} <-
           API.post_message_via_token(
             token,
             integration.channel_id,
             MessageBuilder.build_test_blocks()
           ) do
      :ok
    end
  end

  defp send_test_via_webhook(integration) do
    case SlackIntegrationSchema.webhook_url(integration) do
      nil ->
        {:error, :no_webhook_url}

      url ->
        case API.post_message_via_webhook(url, MessageBuilder.build_test_blocks()) do
          {:ok, _body} -> :ok
          error -> error
        end
    end
  end

  # ============================================================================
  # Delivery
  # ============================================================================

  @impl Channel
  def schedule_for_event(user_id, event_type, meeting, series \\ nil, acted_by \\ nil) do
    if slack_enabled?() do
      user_id
      |> SlackQueries.list_active_integrations_for_event(event_type)
      |> Enum.map(&{&1.id, schedule_delivery(&1, event_type, meeting, series, acted_by)})
    else
      Logger.debug("Slack notifications disabled, skipping",
        user_id: user_id,
        event_type: event_type
      )

      []
    end
  end

  # The list query returns only deliverable integrations subscribed to the
  # event, so each one is scheduled as it stands.
  defp schedule_delivery(integration, event_type, meeting, series, acted_by) do
    SlackWorker.schedule_delivery(
      integration.id,
      event_type,
      meeting.id,
      SeatView.participant_id(meeting),
      series: series,
      acted_by: acted_by,
      start_time: meeting.start_time
    )
  end

  # ============================================================================
  # Token resolution
  # ============================================================================

  @spec resolve_bot_token(SlackIntegrationSchema.t()) :: {:ok, String.t()} | {:error, atom()}
  def resolve_bot_token(%SlackIntegrationSchema{} = integration) do
    case SlackIntegrationSchema.bot_token(integration) do
      nil -> {:error, :no_token}
      token -> {:ok, token}
    end
  end

  # ============================================================================
  # Delivery outcome tracking
  # ============================================================================

  @spec record_success(SlackIntegrationSchema.t()) ::
          {:ok, SlackIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def record_success(%SlackIntegrationSchema{} = integration) do
    SlackQueries.record_success(integration)
  end

  @doc """
  Records a delivery that ended in failure, and switches the integration off
  once the run of failures reaches `FailureLimit`.
  """
  @spec record_failure(SlackIntegrationSchema.t(), String.t()) ::
          {:ok, SlackIntegrationSchema.t()} | {:error, term()}
  def record_failure(%SlackIntegrationSchema{} = integration, reason) do
    with {:ok, updated} <- SlackQueries.increment_failure(integration) do
      if FailureLimit.reached?(updated) do
        auto_disable(updated, DisableReason.failure_limit(reason))
      else
        {:ok, updated}
      end
    end
  end

  @doc "Switches the integration off for `reason`, telling its owner (`ChannelSwitchOff`)."
  @spec auto_disable(SlackIntegrationSchema.t(), String.t()) ::
          {:ok, SlackIntegrationSchema.t()} | {:error, term()}
  def auto_disable(%SlackIntegrationSchema{} = integration, reason) do
    switch_off = fn -> SlackQueries.auto_disable(integration, reason) end

    with {:ok, disabled, previous} <- ChannelSwitchOff.run(:slack, switch_off, &sending?/1) do
      if sending?(previous),
        do: Telemetry.channel_changed(:slack, :disabled, DisableReason.kind(reason))

      {:ok, disabled}
    end
  end

  # Whether an integration being switched off stops anything: one paused, waiting
  # for a channel or (`nil`) auto-disabled already was sending nothing.
  defp sending?(nil), do: false
  defp sending?(integration), do: SlackIntegrationSchema.status(integration) == :active

  # ============================================================================
  # Delivery logs
  # ============================================================================

  @spec list_deliveries(integer(), keyword()) :: [Tymeslot.Slack.SlackDeliverySchema.t()]
  def list_deliveries(integration_id, opts) do
    SlackQueries.list_deliveries(integration_id, opts)
  end

  @spec get_delivery_stats(integer(), keyword()) :: map()
  def get_delivery_stats(integration_id, opts) do
    SlackQueries.get_delivery_stats(integration_id, opts)
  end

  @doc """
  Deletes OAuth installs never finished by picking a channel, once they are
  a day old. Each holds a workspace bot token; an install still in progress
  is younger than that, and a finished or disconnected integration is never
  touched (see `SlackQueries.delete_stale_pending_stubs/1`).
  """
  @spec prune_orphaned_stubs() :: {non_neg_integer(), nil | [term()]}
  def prune_orphaned_stubs do
    SlackQueries.delete_stale_pending_stubs(DateTime.add(DateTime.utc_now(), -1, :day))
  end

  @doc """
  Prunes Slack delivery log rows older than `days`. Called by the
  shared `DataRetentionWorker` so the per-attempt delivery log does not grow
  unbounded. Returns the `{deleted_count, nil}` tuple from `delete_all`.
  """
  @spec prune_deliveries(integer()) :: {non_neg_integer(), nil}
  def prune_deliveries(days) do
    SlackQueries.cleanup_old_deliveries(days)
  end

  # ============================================================================
  # Events & feature checks
  # ============================================================================

  @doc """
  The events a Slack integration can subscribe to, with their translated
  labels; see `EventOptions.options/0`.
  """
  @spec available_events() :: [EventOptions.option()]
  defdelegate available_events, to: EventOptions, as: :options

  @doc """
  Default event subscriptions used when a brand-new integration is created
  (e.g. immediately after an OAuth install, before the user has chosen which
  events to subscribe to).

  Returns the full list of valid events so that fresh integrations notify on
  everything by default; the user can prune later from the dashboard form.
  """
  @spec default_events_for_new_integration() :: [String.t()]
  def default_events_for_new_integration do
    SlackIntegrationSchema.valid_events()
  end

  @spec slack_enabled?() :: boolean()
  def slack_enabled? do
    AppEnv.get_env(:tymeslot, :slack_notifications_allowed, false)
  end

  @doc """
  Returns true only when every prerequisite for the OAuth install flow is in
  place: the feature is enabled, the deployment has declared OAuth available
  via `:slack_oauth_available`, and a Slack client id is configured.

  Self-hosters without a Slack app of their own keep `:slack_oauth_available`
  false and only see the webhook URL flow in the dashboard.
  """
  @spec oauth_mode_available?() :: boolean()
  def oauth_mode_available? do
    slack_enabled?() and
      AppEnv.get_env(:tymeslot, :slack_oauth_available, false) == true and
      not is_nil(AppEnv.get_env(:tymeslot, :slack_client_id))
  end

  # ============================================================================
  # Error translation for the UI
  # ============================================================================

  @doc """
  Translates a low-level Slack API error tuple or a stored
  `disabled_reason` string into a user-facing message suitable for flash
  notifications and inline error banners; see
  `Tymeslot.Slack.ErrorMessages.translate_error/1`.
  """
  @spec translate_error(term()) :: String.t()
  defdelegate translate_error(reason), to: ErrorMessages
end
