defmodule Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries do
  @moduledoc """
  Database queries for webhook/subscription lifecycle management on calendar integrations.

  Covers Google push-channel and Microsoft Graph subscription look-ups,
  expiry/silence detection, token expiry queries and delta-link
  persistence.
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Repo

  @channel_fields %{
    "google" => %{
      id: :google_channel_id,
      expires_at: :google_channel_expires_at,
      notified_at: :last_google_notification_at
    },
    "outlook" => %{
      id: :graph_subscription_id,
      expires_at: :graph_subscription_expires_at,
      notified_at: :last_outlook_notification_at
    }
  }

  # ---------------------------------------------------------------------------
  # Look-ups by webhook/subscription ID
  # ---------------------------------------------------------------------------

  @doc """
  Finds an integration by its Google webhook channel ID.

  Intentionally matches inactive integrations to handle in-flight notifications gracefully.
  Returns `{:ok, integration}` if found, `{:error, :not_found}` otherwise.

  The OAuth tokens are left encrypted: the caller is an unauthenticated
  webhook that has not yet verified the channel token, and it only needs the
  integration's id and secrets.
  """
  @spec get_by_google_channel_id(String.t()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, :not_found}
  def get_by_google_channel_id(channel_id) do
    result =
      CalendarIntegrationSchema
      |> where([c], c.google_channel_id == ^channel_id)
      |> limit(1)
      |> Repo.one()

    case result do
      nil -> {:error, :not_found}
      integration -> {:ok, integration}
    end
  end

  @doc """
  Finds an integration by its Microsoft Graph subscription ID.

  Like `get_by_google_channel_id/1`, matches inactive integrations and leaves
  the OAuth tokens encrypted. Returns `{:ok, integration}` if found,
  `{:error, :not_found}` otherwise.
  """
  @spec get_by_graph_subscription_id(String.t()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, :not_found}
  def get_by_graph_subscription_id(subscription_id) do
    result =
      CalendarIntegrationSchema
      |> where([c], c.graph_subscription_id == ^subscription_id)
      |> limit(1)
      |> Repo.one()

    case result do
      nil -> {:error, :not_found}
      integration -> {:ok, integration}
    end
  end

  @doc """
  Fetches all integrations matching the given Graph subscription IDs in a single query.
  The OAuth tokens are left encrypted, as for `get_by_google_channel_id/1`.
  """
  @spec get_by_graph_subscription_ids([String.t()]) :: [CalendarIntegrationSchema.t()]
  def get_by_graph_subscription_ids([]), do: []

  def get_by_graph_subscription_ids(subscription_ids) do
    CalendarIntegrationSchema
    |> where([c], c.graph_subscription_id in ^subscription_ids)
    |> Repo.all()
  end

  # ---------------------------------------------------------------------------
  # Expiring webhooks / subscriptions
  # ---------------------------------------------------------------------------

  @doc """
  Lists active Google integrations whose webhook channel expires within `hours_ahead` hours.

  Only integrations that have an active channel (non-nil `google_channel_id`) are returned.
  Results are ordered soonest-expiring first.
  """
  @spec list_expiring_google_channels(non_neg_integer()) :: [CalendarIntegrationSchema.t()]
  def list_expiring_google_channels(hours_ahead) do
    list_expiring_webhook_integrations(
      "google",
      :google_channel_id,
      :google_channel_expires_at,
      hours_ahead
    )
  end

  @doc """
  Lists active Outlook integrations whose Graph subscription expires within `hours_ahead` hours.

  Only integrations that have an active subscription (non-nil `graph_subscription_id`) are returned.
  Results are ordered soonest-expiring first.
  """
  @spec list_expiring_outlook_subscriptions(non_neg_integer()) :: [CalendarIntegrationSchema.t()]
  def list_expiring_outlook_subscriptions(hours_ahead) do
    list_expiring_webhook_integrations(
      "outlook",
      :graph_subscription_id,
      :graph_subscription_expires_at,
      hours_ahead
    )
  end

  @doc """
  Lists active Google integrations that have no push channel yet
  (`google_channel_id` is nil) and are still read
  (`CalendarIntegrationQueries.still_reading/1`).

  Used to backfill push channels for integrations connected before
  `WEBHOOK_BASE_URL` was configured. Callers must confirm push is enabled
  before scheduling registration.
  """
  @spec list_unregistered_google_channels() :: [CalendarIntegrationSchema.t()]
  def list_unregistered_google_channels do
    list_unregistered_webhook_integrations("google", :google_channel_id)
  end

  @doc """
  Lists active Outlook integrations that have no Graph subscription yet
  (`graph_subscription_id` is nil) and are still read
  (`CalendarIntegrationQueries.still_reading/1`).

  Used to backfill subscriptions for integrations connected before
  `WEBHOOK_BASE_URL` was configured. Callers must confirm push is enabled
  before scheduling registration.
  """
  @spec list_unregistered_outlook_subscriptions() :: [CalendarIntegrationSchema.t()]
  def list_unregistered_outlook_subscriptions do
    list_unregistered_webhook_integrations("outlook", :graph_subscription_id)
  end

  # ---------------------------------------------------------------------------
  # Silent webhooks / subscriptions
  # ---------------------------------------------------------------------------

  @doc """
  Records now as the time a sync found a change the integration's channel or
  subscription has not announced, unless one is already recorded, it has no
  live channel, the channel was registered at or after `changed_at`, or a
  notification came at or after it.

  One conditional update, so a notification that arrives while the sync runs
  is not overlooked.
  """
  @spec record_unannounced_change(CalendarIntegrationSchema.t(), DateTime.t()) :: :ok
  def record_unannounced_change(%CalendarIntegrationSchema{} = integration, changed_at) do
    case Map.fetch(@channel_fields, integration.provider) do
      {:ok, %{notified_at: notified_at} = fields} ->
        integration.provider
        |> with_live_channel(fields)
        |> where([c], c.id == ^integration.id)
        |> where([c], is_nil(c.unannounced_change_seen_at))
        |> where([c], is_nil(field(c, ^notified_at)) or field(c, ^notified_at) < ^changed_at)
        |> where(
          [c],
          is_nil(c.push_channel_registered_at) or c.push_channel_registered_at < ^changed_at
        )
        |> Repo.update_all(set: [unannounced_change_seen_at: DateTime.utc_now(:second)])

        :ok

      :error ->
        :ok
    end
  end

  @doc """
  Lists the active Google and Outlook integrations whose live channel has
  left a change unannounced since before `seen_before`, longest first. Those
  not synced until their owner reconnects them
  (`CalendarIntegrationQueries.still_reading/1`) or paused by the system are
  left out: their owner has been told already.
  """
  @spec list_silent_channels(DateTime.t()) :: [CalendarIntegrationSchema.t()]
  def list_silent_channels(seen_before) do
    @channel_fields
    |> Enum.flat_map(fn {provider, fields} ->
      provider
      |> with_live_channel(fields)
      |> where([c], c.is_active == true)
      |> CalendarIntegrationQueries.still_reading()
      |> CalendarIntegrationQueries.not_paused_by_system()
      |> where([c], c.unannounced_change_seen_at < ^seen_before)
      |> Repo.all()
    end)
    |> Enum.sort_by(&{DateTime.to_unix(&1.unannounced_change_seen_at), &1.id})
  end

  # ---------------------------------------------------------------------------
  # Expiring tokens
  # ---------------------------------------------------------------------------

  # `needs_reauth` is deliberately NOT excluded here, unlike
  # `list_expiring_webhook_integrations/4`. A flagged integration may be
  # awaiting reconnection for a reason that has nothing to do with its OAuth
  # grant (a deleted booking calendar, no calendar selected), and Microsoft in
  # particular lapses a refresh token after roughly 90 days of inactivity;
  # excluding these integrations from the hourly sweep let their refresh
  # tokens go stale while the owner was still deciding what to reconnect,
  # turning a fixable flag into a dead grant. The one exception is a Google
  # grant already dead (`CalendarIntegrationQueries.without_expired_google_grants/1`),
  # whose token never gets a new expiry and would be due every hour. `Tokens`
  # (on a successful refresh) and `TokenRefreshJob` (on a failed one) keep a
  # flagged integration's `sync_error` intact, so exercising the token here
  # does not erase the reason the dashboard notice and reauth email depend on.
  # One paused by the system (`SystemPause`) is refreshed for the same reason:
  # its owner can switch it back on without reconnecting it.
  @doc """
  Lists Google Calendar integrations with tokens expiring before the given
  threshold, leaving out those Google will not refresh again.
  """
  @spec list_expiring_google_tokens(DateTime.t()) :: [CalendarIntegrationSchema.t()]
  def list_expiring_google_tokens(threshold_datetime) do
    CalendarIntegrationSchema
    |> where([c], c.provider == "google")
    |> where([c], c.is_active == true)
    |> where([c], c.token_expires_at < ^threshold_datetime)
    |> where([c], not is_nil(c.refresh_token_encrypted))
    |> CalendarIntegrationQueries.without_expired_google_grants()
    |> Repo.all()
    |> Enum.map(&CalendarIntegrationSchema.decrypt_oauth_tokens/1)
  end

  @doc """
  Lists Outlook Calendar integrations with tokens expiring before the given threshold.
  """
  @spec list_expiring_outlook_tokens(DateTime.t()) :: [CalendarIntegrationSchema.t()]
  def list_expiring_outlook_tokens(threshold_datetime) do
    CalendarIntegrationSchema
    |> where([c], c.provider == "outlook")
    |> where([c], c.is_active == true)
    |> where([c], c.token_expires_at < ^threshold_datetime)
    |> where([c], not is_nil(c.refresh_token_encrypted))
    |> Repo.all()
    |> Enum.map(&CalendarIntegrationSchema.decrypt_oauth_tokens/1)
  end

  # ---------------------------------------------------------------------------
  # Webhook state mutations
  # ---------------------------------------------------------------------------

  @doc """
  Persists Google push channel fields and touches last_external_sync_at. Every
  registration is a new channel, so its time is recorded and a change the last
  one left unannounced is forgotten.

  The integration returned carries the default booking calendar stored by now,
  which may have changed since `integration` was read to register the channel.
  """
  @spec update_push_channel(CalendarIntegrationSchema.t(), map()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def update_push_channel(integration, attrs) do
    integration
    |> CalendarIntegrationSchema.bookkeeping_changeset(
      Map.put(attrs, :last_external_sync_at, DateTime.utc_now(:second))
    )
    |> start_channel()
    |> Repo.update(returning: [:default_booking_calendar_id])
  end

  @doc """
  Persists Microsoft Graph subscription fields and touches
  last_external_sync_at. `attrs` naming a `:graph_subscription_id` is a new
  subscription, so its time is recorded and a change the last one left
  unannounced is forgotten; a renewal is the same one, and keeps both.

  Refused, with an error changeset, once the integration has been connected to
  another account than `integration` was read with: the fields are of the old one.
  """
  @spec update_graph_subscription(CalendarIntegrationSchema.t(), map()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def update_graph_subscription(integration, attrs) do
    changeset =
      CalendarIntegrationSchema.bookkeeping_changeset(
        integration,
        Map.put(attrs, :last_external_sync_at, DateTime.utc_now(:second))
      )

    if Map.has_key?(attrs, :graph_subscription_id),
      do: changeset |> start_channel() |> update_same_account(),
      else: update_same_account(changeset)
  end

  @doc """
  Updates the delta link and last_external_sync_at for an integration, unless it
  has changed account, as for `update_graph_subscription/2`.
  """
  @spec update_delta_link(CalendarIntegrationSchema.t(), String.t() | nil) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def update_delta_link(integration, delta_link) do
    integration
    |> Changeset.change(%{
      graph_delta_link: delta_link,
      last_external_sync_at: DateTime.utc_now(:second)
    })
    |> update_same_account()
  end

  @doc """
  Merges `fields` into the stored feed of the Outlook calendar `calendar_id`
  (`graph_calendar_feeds`), creating it when there is none, unless
  `existing_only: true` is given.

  One atomic jsonb edit rather than a changeset over the whole map: a sync
  writes each calendar's feed from the integration it loaded at the start,
  so replacing the map would drop what it wrote for another calendar
  earlier in the same run.
  """
  @spec put_calendar_feed(CalendarIntegrationSchema.t(), String.t(), map(), keyword()) :: :ok
  def put_calendar_feed(%CalendarIntegrationSchema{id: id}, calendar_id, fields, opts \\ [])
      when is_binary(calendar_id) and is_map(fields) do
    integration = from(ci in CalendarIntegrationSchema, where: ci.id == ^id)

    integration =
      if Keyword.get(opts, :existing_only, false),
        do:
          where(
            integration,
            [ci],
            fragment("? \\? ?::text", ci.graph_calendar_feeds, ^calendar_id)
          ),
        else: integration

    query =
      from(ci in integration,
        update: [
          set: [
            graph_calendar_feeds:
              fragment(
                "COALESCE(?, '{}'::jsonb) || jsonb_build_object(?::text, COALESCE(? -> ?::text, '{}'::jsonb) || ?::jsonb)",
                ci.graph_calendar_feeds,
                ^calendar_id,
                ci.graph_calendar_feeds,
                ^calendar_id,
                type(^fields, :map)
              )
          ]
        ]
      )

    Repo.update_all(query, [])
    :ok
  end

  @doc """
  Updates what the feed of the Outlook calendar `calendar_id` yielded
  (`Outlook.FeedHoldings`): adds `added`, its event ids by uid, and forgets
  `forgotten`, by uid. With `replace: true` the feed's yielded copies
  become `added` alone. Atomic, as `put_calendar_feed/3` is, and for the
  same reason.
  """
  @spec update_yielded(CalendarIntegrationSchema.t(), String.t(), map(), [String.t()], keyword()) ::
          :ok
  def update_yielded(
        %CalendarIntegrationSchema{id: id},
        calendar_id,
        added,
        forgotten,
        opts \\ []
      )
      when is_binary(calendar_id) and is_map(added) and is_list(forgotten) do
    # A null list of forgotten uids starts from no copies at all.
    forgotten = if Keyword.get(opts, :replace, false), do: nil, else: forgotten

    query =
      from(ci in CalendarIntegrationSchema,
        where: ci.id == ^id,
        update: [
          set: [
            graph_calendar_feeds:
              fragment(
                """
                COALESCE(?, '{}'::jsonb) || jsonb_build_object(?::text,
                  COALESCE(? -> ?::text, '{}'::jsonb) || jsonb_build_object('yielded',
                    CASE WHEN ?::text[] IS NULL THEN '{}'::jsonb
                    ELSE COALESCE(? -> ?::text -> 'yielded', '{}'::jsonb) - ?::text[] END
                    || ?::jsonb))
                """,
                ci.graph_calendar_feeds,
                ^calendar_id,
                ci.graph_calendar_feeds,
                ^calendar_id,
                ^forgotten,
                ci.graph_calendar_feeds,
                ^calendar_id,
                ^forgotten,
                type(^added, :map)
              )
          ]
        ]
      )

    Repo.update_all(query, [])
    :ok
  end

  @doc "Forgets the stored feeds of the Outlook calendars `calendar_ids`."
  @spec drop_calendar_feeds(CalendarIntegrationSchema.t(), [String.t()]) :: :ok
  def drop_calendar_feeds(%CalendarIntegrationSchema{id: id}, calendar_ids)
      when is_list(calendar_ids) do
    query =
      from(ci in CalendarIntegrationSchema,
        where: ci.id == ^id,
        update: [
          set: [
            graph_calendar_feeds:
              fragment("? - ?::text[]", ci.graph_calendar_feeds, ^calendar_ids)
          ]
        ]
      )

    Repo.update_all(query, [])
    :ok
  end

  @doc """
  Touches the notification timestamp for the given integration and field, and
  forgets a change left unannounced: the channel works.
  """
  @spec touch_notification_at(CalendarIntegrationSchema.t(), atom()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def touch_notification_at(integration, field)
      when field in [:last_google_notification_at, :last_outlook_notification_at] do
    integration
    |> Changeset.change(%{field => DateTime.utc_now(:second)})
    |> forget_unannounced_change()
    |> Repo.update()
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # Updates the row only while it is connected to the account it was read with,
  # under a row lock, which a reconnect's update waits for.
  defp update_same_account(
         %Changeset{data: %{id: id, provider_account_id: account_id}} = changeset
       ) do
    same_account =
      from(ci in CalendarIntegrationSchema,
        where: ci.id == ^id,
        where:
          fragment("? IS NOT DISTINCT FROM ?", ci.provider_account_id, type(^account_id, :string)),
        select: ci.id,
        lock: "FOR UPDATE"
      )

    Repo.transact(fn ->
      if Repo.one(same_account),
        do: Repo.update(changeset),
        else: {:error, Changeset.add_error(changeset, :provider_account_id, "has changed")}
    end)
  end

  # An integration not synced until it is reconnected is left out for the same
  # reason as in `list_unregistered_webhook_integrations/2`: renewing its
  # channel re-runs a registration that cannot succeed until its owner acts.
  # So is one paused by the system.
  defp list_expiring_webhook_integrations(provider, id_field, expires_at_field, hours_ahead) do
    threshold = DateTime.add(DateTime.utc_now(), hours_ahead, :hour)

    CalendarIntegrationSchema
    |> where([c], c.provider == ^provider)
    |> where([c], c.is_active == true)
    |> CalendarIntegrationQueries.still_reading()
    |> CalendarIntegrationQueries.not_paused_by_system()
    |> where([c], not is_nil(field(c, ^id_field)))
    |> where([c], field(c, ^expires_at_field) < ^threshold)
    |> order_by([c], asc: field(c, ^expires_at_field))
    |> Repo.all()
  end

  defp list_unregistered_webhook_integrations(provider, id_field) do
    CalendarIntegrationSchema
    |> where([c], c.provider == ^provider)
    |> where([c], c.is_active == true)
    |> CalendarIntegrationQueries.still_reading()
    |> CalendarIntegrationQueries.not_paused_by_system()
    |> where([c], is_nil(field(c, ^id_field)))
    |> Repo.all()
  end

  defp with_live_channel(provider, %{id: id, expires_at: expires_at}) do
    now = DateTime.utc_now()

    CalendarIntegrationSchema
    |> where([c], c.provider == ^provider)
    |> where([c], not is_nil(field(c, ^id)))
    |> where([c], field(c, ^expires_at) > ^now)
  end

  defp start_channel(changeset) do
    changeset
    |> Changeset.put_change(:push_channel_registered_at, DateTime.utc_now(:second))
    |> forget_unannounced_change()
  end

  # A channel registered or heard from starts with nothing held against it.
  # Forced, because the struct in hand may predate the sync that recorded it.
  defp forget_unannounced_change(changeset),
    do: Changeset.force_change(changeset, :unannounced_change_seen_at, nil)
end
