defmodule Tymeslot.Telegram do
  @moduledoc """
  Context module for Telegram integration management and delivery.

  An integration sends each booking's attendee details to a Telegram chat, so
  everything that decides which chat that is needs a recent sign-in: the
  acting browser's session token as the `:session_token` option
  (`Tymeslot.Auth.RecentAuth`), refused with
  `{:error, :reauthentication_required}` otherwise. That is creating an
  own-bot integration, changing its chat or bot token, and every step that
  issues a link token the shared bot links a chat by (starting the link flow,
  refreshing the token, reconnecting). Renaming, changing the events,
  toggling, testing, disconnecting and deleting need none.
  """

  @behaviour Tymeslot.Notifications.Channel
  @behaviour Tymeslot.Security.EncryptedStorage

  use Gettext, backend: TymeslotWeb.Gettext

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
  alias Tymeslot.Security.SharedSecret

  alias Tymeslot.Telegram.{
    API,
    ChannelReport,
    Installation,
    Linking,
    MessageBuilder,
    TelegramDeliverySchema,
    TelegramIntegrationSchema
  }

  alias Tymeslot.Telegram.TelegramQueries
  alias Tymeslot.Workers.TelegramWorker

  @impl Tymeslot.Security.EncryptedStorage
  def encrypted_storage,
    do:
      {TelegramIntegrationSchema.__schema__(:source),
       TelegramIntegrationSchema.encrypted_credential_fields()}

  # ============================================================================
  # CRUD Operations
  # ============================================================================

  @spec list_integrations(integer()) :: [TelegramIntegrationSchema.t()]
  def list_integrations(user_id) do
    TelegramQueries.list_integrations(user_id)
  end

  @spec get_integration(integer(), integer()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, :not_found}
  def get_integration(id, user_id) do
    TelegramQueries.get_integration(id, user_id)
  end

  @doc """
  Saves a new integration for `user_id`. Needs a recent sign-in
  (`opts[:session_token]`, see the moduledoc).

  With `test_first: true` it first sends a test message to the chat and saves
  only once that arrives, returning the failure reason otherwise. The test
  follows the sign-in check, so a refused save sends nothing.
  """
  @spec create_integration(integer(), map(), keyword()) ::
          {:ok, TelegramIntegrationSchema.t()}
          | {:error,
             Ecto.Changeset.t()
             | test_error()
             | :insufficient_plan
             | :feature_access_checker_failed
             | :feature_disabled
             | :reauthentication_required}
  def create_integration(user_id, attrs, opts \\ []) do
    if telegram_enabled?() do
      attrs = attrs |> Map.put(:user_id, user_id) |> Map.put(:bot_mode, installation_bot_mode())

      with :ok <- Features.check_access(user_id, :automations_allowed),
           :ok <- require_recent_auth(user_id, opts),
           :ok <- maybe_send_test(attrs, opts[:test_first]) do
        attrs |> TelegramQueries.create_integration() |> ChannelReport.created()
      end
    else
      {:error, :feature_disabled}
    end
  end

  # The unsaved integration as the save would cast it, so the test goes to the
  # chat and through the bot the row will hold.
  defp maybe_send_test(attrs, true) do
    %TelegramIntegrationSchema{user_id: attrs.user_id, bot_mode: attrs.bot_mode}
    |> Changeset.cast(attrs, [:chat_id, :bot_token])
    |> Changeset.apply_changes()
    |> send_test()
  end

  defp maybe_send_test(_attrs, _test_first), do: :ok

  @doc """
  Saves the organiser's edits to `integration`. A new chat or bot token on an
  own-bot integration needs a recent sign-in (`opts[:session_token]`, see the
  moduledoc).
  """
  @spec update_integration(TelegramIntegrationSchema.t(), map(), keyword()) ::
          {:ok, TelegramIntegrationSchema.t()}
          | {:error,
             Ecto.Changeset.t()
             | :insufficient_plan
             | :feature_access_checker_failed
             | :reauthentication_required}
  def update_integration(integration, attrs, opts \\ []) do
    with :ok <- Features.check_access(integration.user_id, :automations_allowed),
         :ok <- require_recent_auth_for_new_chat(integration, attrs, opts) do
      TelegramQueries.update_integration(integration, attrs)
    end
  end

  defp require_recent_auth_for_new_chat(integration, attrs, opts) do
    if new_chat_or_bot?(integration, attrs),
      do: require_recent_auth(integration.user_id, opts),
      else: :ok
  end

  # Only an own-bot integration takes its chat and token from the form (a
  # shared-bot one ignores both); they are cast as the save casts them. The
  # loaded row carries no plaintext token, so a given one is compared with the
  # decrypted stored one.
  defp new_chat_or_bot?(%TelegramIntegrationSchema{bot_mode: :own} = integration, attrs) do
    changeset = Changeset.cast(integration, attrs, [:chat_id, :bot_token])

    Changeset.changed?(changeset, :chat_id) or
      case Changeset.fetch_change(changeset, :bot_token) do
        {:ok, token} -> token != TelegramIntegrationSchema.decrypt_token(integration).bot_token
        :error -> false
      end
  end

  defp new_chat_or_bot?(_shared_bot, _attrs), do: false

  defp require_recent_auth(user_id, opts),
    do: Auth.require_recent_authentication(user_id, opts[:session_token])

  @spec delete_integration(TelegramIntegrationSchema.t()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def delete_integration(integration) do
    with {:ok, _deleted} = result <- TelegramQueries.delete_integration(integration) do
      ChannelReport.removed()
      result
    end
  end

  @doc """
  Pauses or resumes an integration. One already in the state asked for is
  returned as it is, with nothing written or reported.
  """
  @spec set_integration_active(TelegramIntegrationSchema.t(), boolean()) ::
          {:ok, TelegramIntegrationSchema.t()}
          | {:error, Ecto.Changeset.t() | Features.access_error() | :invalid_state}
  def set_integration_active(
        %TelegramIntegrationSchema{is_active: active?} = integration,
        active?
      ),
      do: {:ok, integration}

  def set_integration_active(%TelegramIntegrationSchema{} = integration, active?) do
    status = TelegramIntegrationSchema.derive_status(integration).status

    if status in [:active, :paused] do
      with :ok <- Features.check_access(integration.user_id, :automations_allowed) do
        integration |> TelegramQueries.set_active(active?) |> ChannelReport.state()
      end
    else
      {:error, :invalid_state}
    end
  end

  @spec reenable_integration(TelegramIntegrationSchema.t()) ::
          {:ok, TelegramIntegrationSchema.t()}
          | {:error, Ecto.Changeset.t() | Features.access_error()}
  def reenable_integration(integration) do
    with :ok <- Features.check_access(integration.user_id, :automations_allowed) do
      integration |> TelegramQueries.enable_integration() |> ChannelReport.state()
    end
  end

  # ============================================================================
  # Testing
  # ============================================================================

  @typedoc "Why a test message did not go through; see `translate_error/1`."
  @type test_error ::
          :no_chat
          | :no_token
          | :no_shared_token
          | {:api_error, non_neg_integer(), String.t()}
          | {:transport_error, String.t()}

  @doc """
  Sends a test message to the integration's chat. A failure is a reason,
  not text; `translate_error/1` renders it for the organiser.
  Refused, sending nothing, while the owner's plan doesn't include
  automations; an integration not yet saved names its owner in `user_id`.
  """
  @spec test_integration(TelegramIntegrationSchema.t()) ::
          :ok | {:error, test_error() | Features.access_error()}
  def test_integration(%TelegramIntegrationSchema{user_id: user_id} = integration) do
    with :ok <- Features.check_access(user_id, :automations_allowed),
         do: send_test(integration)
  end

  defp send_test(%TelegramIntegrationSchema{chat_id: nil}), do: {:error, :no_chat}

  defp send_test(%TelegramIntegrationSchema{} = integration) do
    case resolve_bot_token(integration) do
      {:ok, token} ->
        message = MessageBuilder.build_test_message()
        send_telegram_message(token, integration.chat_id, message)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ============================================================================
  # Delivery
  # ============================================================================

  @impl Channel
  def schedule_for_event(user_id, event_type, meeting, series \\ nil, acted_by \\ nil) do
    if telegram_enabled?() do
      user_id
      |> TelegramQueries.list_active_integrations_for_event(event_type)
      |> Enum.map(&{&1.id, schedule_delivery(&1, event_type, meeting, series, acted_by)})
    else
      Logger.debug("Telegram notifications disabled, skipping",
        user_id: user_id,
        event_type: event_type
      )

      []
    end
  end

  # The list query returns only deliverable integrations subscribed to the
  # event, so each one is scheduled as it stands.
  defp schedule_delivery(integration, event_type, meeting, series, acted_by) do
    TelegramWorker.schedule_delivery(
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
  # Token Resolution
  # ============================================================================

  @spec resolve_bot_token(TelegramIntegrationSchema.t()) :: {:ok, String.t()} | {:error, atom()}
  def resolve_bot_token(%TelegramIntegrationSchema{bot_mode: :shared}) do
    case AppEnv.get_env(:tymeslot, :telegram_bot_token) do
      nil -> {:error, :no_shared_token}
      token -> {:ok, token}
    end
  end

  def resolve_bot_token(%TelegramIntegrationSchema{bot_mode: :own} = integration) do
    decrypted = TelegramIntegrationSchema.decrypt_token(integration)

    case decrypted.bot_token do
      nil -> {:error, :no_token}
      token -> {:ok, token}
    end
  end

  # ============================================================================
  # Account Linking (Shared Bot Mode)
  # ============================================================================

  @doc "See `Linking.link_token_ttl_ms/0`."
  @spec link_token_ttl_ms() :: pos_integer()
  defdelegate link_token_ttl_ms, to: Linking

  @doc "See `Linking.start_link_flow/2`."
  @spec start_link_flow(integer(), keyword()) :: Linking.start_result()
  defdelegate start_link_flow(user_id, opts \\ []), to: Linking

  @doc "See `Linking.discard_pending/1`."
  @spec discard_pending(TelegramIntegrationSchema.t()) :: :ok
  defdelegate discard_pending(integration), to: Linking

  @doc "See `Linking.generate_link_token/0`."
  @spec generate_link_token() :: String.t()
  defdelegate generate_link_token, to: Linking

  @doc "See `Linking.refresh_link_token/2`."
  @spec refresh_link_token(TelegramIntegrationSchema.t(), keyword()) ::
          {:ok, String.t()}
          | {:error, :not_found | :reauthentication_required | Ecto.Changeset.t()}
  defdelegate refresh_link_token(integration, opts \\ []), to: Linking

  @doc "See `Linking.build_deep_link/1`."
  @spec build_deep_link(String.t()) :: String.t()
  defdelegate build_deep_link(token), to: Linking

  @doc "See `Linking.handle_start_payload/2`."
  @spec handle_start_payload(String.t(), String.t() | integer()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, atom() | Ecto.Changeset.t()}
  defdelegate handle_start_payload(token, chat_id), to: Linking

  @doc "See `Linking.disconnect_integration/1`."
  @spec disconnect_integration(TelegramIntegrationSchema.t()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, :own_bot_mode | :not_found}
  defdelegate disconnect_integration(integration), to: Linking

  @doc "See `Linking.reconnect_integration/2`."
  @spec reconnect_integration(TelegramIntegrationSchema.t(), keyword()) ::
          {:ok, TelegramIntegrationSchema.t(), String.t()}
          | {:error, :own_bot_mode | :not_found | :reauthentication_required | Ecto.Changeset.t()}
  defdelegate reconnect_integration(integration, opts \\ []), to: Linking

  # ============================================================================
  # Delivery Outcome Tracking
  # ============================================================================

  @spec record_success(TelegramIntegrationSchema.t()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def record_success(%TelegramIntegrationSchema{} = integration) do
    TelegramQueries.record_success(integration)
  end

  @doc """
  Records a delivery that ended in failure, and switches the integration off
  once the run of failures reaches `FailureLimit`.
  """
  @spec record_failure(TelegramIntegrationSchema.t(), String.t()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, term()}
  def record_failure(%TelegramIntegrationSchema{} = integration, _reason) do
    with {:ok, updated} <- TelegramQueries.increment_failure(integration) do
      if FailureLimit.reached?(updated) do
        auto_disable(updated, "too_many_failures")
      else
        {:ok, updated}
      end
    end
  end

  @doc "Switches the integration off for `reason`, telling its owner (`ChannelSwitchOff`)."
  @spec auto_disable(TelegramIntegrationSchema.t(), String.t()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, term()}
  def auto_disable(%TelegramIntegrationSchema{} = integration, reason) do
    switch_off = fn -> TelegramQueries.auto_disable(integration, reason) end

    with {:ok, disabled, previous} <-
           ChannelSwitchOff.run(:telegram, switch_off, &ChannelReport.sending?/1) do
      ChannelReport.auto_disabled(previous, reason)
      {:ok, disabled}
    end
  end

  @doc """
  Rewrites the chat id after Telegram reports a group's supergroup upgrade.

  Telegram issues a fresh chat id when a group upgrades to a supergroup; the
  old id is permanently dead. This does not go through `update_integration/2`
  because it is a delivery-time correction, not a user-initiated edit, and
  must not be gated behind a feature-access check.
  """
  @spec migrate_chat_id(TelegramIntegrationSchema.t(), String.t()) ::
          {:ok, TelegramIntegrationSchema.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def migrate_chat_id(%TelegramIntegrationSchema{} = integration, new_chat_id) do
    TelegramQueries.update_link_state(integration, %{chat_id: new_chat_id})
  end

  # ============================================================================
  # Delivery Logs
  # ============================================================================

  @spec list_deliveries(integer(), keyword()) :: [TelegramDeliverySchema.t()]
  def list_deliveries(integration_id, opts) do
    TelegramQueries.list_deliveries(integration_id, opts)
  end

  @spec get_delivery_stats(integer(), keyword()) :: %{
          required(:total) => non_neg_integer(),
          required(:successful) => non_neg_integer(),
          required(:failed) => non_neg_integer(),
          required(:success_rate) => float(),
          required(:period_days) => non_neg_integer()
        }
  def get_delivery_stats(integration_id, opts) do
    TelegramQueries.get_delivery_stats(integration_id, opts)
  end

  @doc """
  Prunes Telegram delivery log rows older than `days`. Called by
  the shared `DataRetentionWorker` so the per-attempt delivery log does not
  grow unbounded. Returns the `{deleted_count, nil}` tuple from `delete_all`.
  """
  @spec prune_deliveries(integer()) :: {non_neg_integer(), nil}
  def prune_deliveries(days) do
    TelegramQueries.cleanup_old_deliveries(days)
  end

  @doc """
  Deletes abandoned setup stubs: integrations a user created by starting the
  link flow and never finished linking. Called by the shared
  `DataRetentionWorker` rather than by any read path. Returns the
  `{deleted_count, nil}` tuple from `delete_all`.
  """
  @spec prune_orphaned_stubs() :: {non_neg_integer(), nil | [term()]}
  def prune_orphaned_stubs do
    TelegramQueries.cleanup_orphaned_stubs()
  end

  # ============================================================================
  # Events & Feature Checks
  # ============================================================================

  @doc """
  The events a Telegram integration can subscribe to, with their translated
  labels; see `EventOptions.options/0`.
  """
  @spec available_events() :: [EventOptions.option()]
  defdelegate available_events, to: EventOptions, as: :options

  @doc "See `Installation.shared_bot_mode?/0`."
  @spec shared_bot_mode?() :: boolean()
  defdelegate shared_bot_mode?, to: Installation

  @doc """
  The bot mode the integration form validates and renders against. An edit
  follows the integration's own mode, which never changes after creation;
  creating one follows the installation's, which is the mode it will get.
  """
  @spec form_bot_mode(:create | :edit, TelegramIntegrationSchema.t() | nil) ::
          TelegramIntegrationSchema.bot_mode()
  def form_bot_mode(:edit, %TelegramIntegrationSchema{bot_mode: bot_mode}), do: bot_mode
  def form_bot_mode(_mode, _integration), do: installation_bot_mode()

  defp installation_bot_mode, do: if(shared_bot_mode?(), do: :shared, else: :own)

  @doc "See `Installation.telegram_enabled?/0`."
  @spec telegram_enabled?() :: boolean()
  defdelegate telegram_enabled?, to: Installation

  @doc """
  Whether `received` is the shared bot's webhook secret, as Telegram echoes it
  in the `X-Telegram-Bot-Api-Secret-Token` header.

  An unset or empty configured secret never matches, so a deployment that sets
  `TELEGRAM_WEBHOOK_SECRET` to an empty string refuses every update rather
  than accepting the ones that send an empty header.
  """
  @spec valid_webhook_secret?(String.t() | nil) :: boolean()
  def valid_webhook_secret?(received) do
    SharedSecret.matches?(received, AppEnv.get_env(:tymeslot, :telegram_webhook_secret))
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp send_telegram_message(bot_token, chat_id, text) do
    case API.send_message(bot_token, chat_id, text) do
      {:ok, status, _body} when status >= 200 and status < 300 ->
        :ok

      {:ok, status, body} ->
        {:error, {:api_error, status, api_description(body)}}

      {:error, reason} ->
        {:error, {:transport_error, reason}}
    end
  end

  # Telegram explains a refusal in the body's `description`; anything else
  # is shown cut short rather than in full.
  defp api_description(body) do
    case Jason.decode(body) do
      {:ok, %{"description" => description}} when is_binary(description) -> description
      _other -> truncate(body, 200)
    end
  end

  @doc "Renders a `test_integration/1` failure for the organiser, in their language."
  @spec translate_error(test_error()) :: String.t()
  def translate_error(:no_chat),
    do: dgettext("dashboard_automation_chat", "No chat is linked to this integration yet")

  def translate_error(:no_token),
    do: dgettext("dashboard_automation_chat", "The bot token is missing")

  def translate_error(:no_shared_token),
    do: dgettext("dashboard_automation_chat", "The shared Telegram bot is not configured")

  def translate_error({:api_error, status, description}) do
    dgettext(
      "dashboard_automation_chat",
      "Telegram refused the message (%{status}): %{description}",
      status: status,
      description: description
    )
  end

  def translate_error({:transport_error, _reason}),
    do: dgettext("dashboard_automation_chat", "Could not reach Telegram")

  defp truncate(text, max) when is_binary(text) do
    if String.length(text) > max do
      String.slice(text, 0, max) <> "..."
    else
      text
    end
  end
end
