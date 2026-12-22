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
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo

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
  (`google_channel_id` is nil) and are not awaiting reauthorisation.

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
  (`graph_subscription_id` is nil) and are not awaiting reauthorisation.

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
  Returns active Google integrations where the channel has not sent a notification
  since `cutoff_dt` (or never) AND the channel is not expired AND there is at least
  one confirmed meeting linked to the integration since `meeting_since_dt`.
  """
  @spec list_silent_google_channels(DateTime.t(), DateTime.t()) :: [CalendarIntegrationSchema.t()]
  def list_silent_google_channels(cutoff_dt, meeting_since_dt) do
    list_silent_webhook_integrations(
      "google",
      :google_channel_id,
      :google_channel_expires_at,
      :last_google_notification_at,
      cutoff_dt,
      meeting_since_dt
    )
  end

  @doc """
  Returns active Outlook integrations where the subscription has not sent a notification
  since `cutoff_dt` (or never) AND the subscription is not expired AND there is at least
  one confirmed meeting linked to the integration since `meeting_since_dt`.
  """
  @spec list_silent_outlook_subscriptions(DateTime.t(), DateTime.t()) :: [
          CalendarIntegrationSchema.t()
        ]
  def list_silent_outlook_subscriptions(cutoff_dt, meeting_since_dt) do
    list_silent_webhook_integrations(
      "outlook",
      :graph_subscription_id,
      :graph_subscription_expires_at,
      :last_outlook_notification_at,
      cutoff_dt,
      meeting_since_dt
    )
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
  # whose token never gets a new expiry and would be due every hour. `Tokens.persist_and_return/4`
  # and `TokenRefreshJob.handle_refresh_error/3` are responsible for keeping
  # `sync_error` intact for a flagged integration across both a successful and
  # a failed refresh, so exercising the token here does not erase the reason
  # the dashboard notice and reauth email depend on.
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

  @doc "Persists Google push channel fields and touches last_external_sync_at."
  @spec update_push_channel(CalendarIntegrationSchema.t(), map()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def update_push_channel(integration, attrs) do
    integration
    |> CalendarIntegrationSchema.bookkeeping_changeset(
      Map.put(attrs, :last_external_sync_at, DateTime.utc_now(:second))
    )
    |> Repo.update()
  end

  @doc "Persists Microsoft Graph subscription fields and touches last_external_sync_at."
  @spec update_graph_subscription(CalendarIntegrationSchema.t(), map()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def update_graph_subscription(integration, attrs) do
    integration
    |> CalendarIntegrationSchema.bookkeeping_changeset(
      Map.put(attrs, :last_external_sync_at, DateTime.utc_now(:second))
    )
    |> Repo.update()
  end

  @doc "Updates the delta link and last_external_sync_at for an integration."
  @spec update_delta_link(CalendarIntegrationSchema.t(), String.t() | nil) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def update_delta_link(integration, delta_link) do
    integration
    |> Changeset.change(%{
      graph_delta_link: delta_link,
      last_external_sync_at: DateTime.utc_now(:second)
    })
    |> Repo.update()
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

  @doc "Touches the notification timestamp for the given integration and field."
  @spec touch_notification_at(CalendarIntegrationSchema.t(), atom()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def touch_notification_at(integration, field)
      when field in [:last_google_notification_at, :last_outlook_notification_at] do
    integration
    |> Changeset.change(%{field => DateTime.utc_now(:second)})
    |> Repo.update()
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  # `needs_reauth` is excluded for the same reason as in
  # `list_unregistered_webhook_integrations/2`: renewing a channel for an
  # integration awaiting reconnection re-runs a registration that cannot
  # succeed until its owner acts.
  defp list_expiring_webhook_integrations(provider, id_field, expires_at_field, hours_ahead) do
    threshold = DateTime.add(DateTime.utc_now(), hours_ahead, :hour)

    CalendarIntegrationSchema
    |> where([c], c.provider == ^provider)
    |> where([c], c.is_active == true)
    |> where([c], c.needs_reauth == false)
    |> where([c], not is_nil(field(c, ^id_field)))
    |> where([c], field(c, ^expires_at_field) < ^threshold)
    |> order_by([c], asc: field(c, ^expires_at_field))
    |> Repo.all()
  end

  defp list_unregistered_webhook_integrations(provider, id_field) do
    CalendarIntegrationSchema
    |> where([c], c.provider == ^provider)
    |> where([c], c.is_active == true)
    |> where([c], c.needs_reauth == false)
    |> where([c], is_nil(field(c, ^id_field)))
    |> Repo.all()
  end

  defp list_silent_webhook_integrations(
         provider,
         sub_id_field,
         expires_at_field,
         notification_at_field,
         cutoff_dt,
         meeting_since_dt
       ) do
    now = DateTime.utc_now()

    meeting_integration_ids =
      from(m in MeetingSchema,
        where: m.status == :confirmed and m.start_time >= ^meeting_since_dt,
        where: not is_nil(m.calendar_integration_id),
        select: m.calendar_integration_id,
        distinct: true
      )

    Repo.all(
      from(i in CalendarIntegrationSchema,
        where:
          i.provider == ^provider and
            i.is_active == true and
            not is_nil(field(i, ^sub_id_field)) and
            not is_nil(field(i, ^expires_at_field)) and
            field(i, ^expires_at_field) > ^now and
            (is_nil(field(i, ^notification_at_field)) or
               field(i, ^notification_at_field) < ^cutoff_dt),
        where: i.id in subquery(meeting_integration_ids)
      )
    )
  end
end
