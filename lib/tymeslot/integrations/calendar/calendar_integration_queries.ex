defmodule Tymeslot.Integrations.Calendar.CalendarIntegrationQueries do
  @moduledoc """
  Database queries for calendar integrations.
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Telemetry
  alias Tymeslot.Repo

  @doc """
  Gets all active calendar integrations for a user, credentials left encrypted.

  Callers that read credentials go through
  `Calendar.IntegrationLookup.list_active_calendar_integrations/1`, which decrypts the
  readable rows and flags the rest for reconnection. Decrypting here would let
  one row that no longer decrypts raise for the whole listing.
  """
  @spec list_active_for_user(integer()) :: [CalendarIntegrationSchema.t()]
  def list_active_for_user(user_id) do
    CalendarIntegrationSchema
    |> where([c], c.user_id == ^user_id and c.is_active == true)
    |> order_by([c], asc: c.name)
    |> Repo.all()
  end

  @doc """
  Whether the user has an active calendar integration whose provider is not
  one of `excluded_providers`.
  """
  @spec active_exists_except?(integer(), [String.t()]) :: boolean()
  def active_exists_except?(user_id, excluded_providers) do
    CalendarIntegrationSchema
    |> where([c], c.user_id == ^user_id and c.is_active == true)
    |> where([c], c.provider not in ^excluded_providers)
    |> Repo.exists?()
  end

  @doc "Whether the user has any calendar integration at all, active or not."
  @spec exists_for_user?(integer()) :: boolean()
  def exists_for_user?(user_id) do
    CalendarIntegrationSchema
    |> where([c], c.user_id == ^user_id)
    |> Repo.exists?()
  end

  @doc """
  The user's active integrations that need their owner to act, by name:
  those flagged `needs_reauth`, those paused by the system (`SystemPause`)
  and those with a calendar their server will not let be read
  (`ReadRefusal`). Credentials are left encrypted.
  """
  @spec list_active_awaiting_owner(integer()) :: [CalendarIntegrationSchema.t()]
  def list_active_awaiting_owner(user_id) do
    CalendarIntegrationSchema
    |> where([c], c.user_id == ^user_id and c.is_active == true)
    |> where(
      [c],
      c.needs_reauth == true or not is_nil(c.paused_by_system_at) or
        not is_nil(c.reads_refused_calendar_id)
    )
    |> order_by([c], asc: c.name)
    |> Repo.all()
  end

  @doc "Of `user_ids`, those with at least one active calendar integration."
  @spec user_ids_with_active([integer()]) :: [integer()]
  def user_ids_with_active([]), do: []

  def user_ids_with_active(user_ids) when is_list(user_ids) do
    CalendarIntegrationSchema
    |> where([c], c.user_id in ^user_ids and c.is_active == true)
    |> distinct(true)
    |> select([c], c.user_id)
    |> Repo.all()
  end

  @doc """
  Gets all active calendar integrations across all users.

  Credentials are deliberately left encrypted: decrypting every row would let a single row that no
  longer decrypts (a changed key, corrupt bytes) abort the whole listing.
  """
  @spec list_all_active() :: list(CalendarIntegrationSchema.t())
  def list_all_active do
    active_query()
    |> order_by([c], asc: c.name)
    |> Repo.all()
  end

  @doc """
  The query for every active integration across all users. For other
  queries modules to join against.
  """
  @spec active_query() :: Ecto.Query.t()
  def active_query, do: where(CalendarIntegrationSchema, [c], c.is_active == true)

  @doc """
  The query for every active integration a scheduled check can learn something
  about: `active_query/0` without those paused by the system (`SystemPause`),
  the Google calendars whose grant is gone (`without_expired_google_grants/1`)
  and any other calendar but Google's and Outlook's awaiting reconnection.

  A flagged CalDAV, Exchange or feed calendar holds credentials or a link its
  server refused, which stay refused until the owner replaces them. A flagged
  Google or Outlook one may hold a grant that still works.
  """
  @spec probeable_query() :: Ecto.Query.t()
  def probeable_query do
    active_query()
    |> not_paused_by_system()
    |> without_expired_google_grants()
    |> where(
      [c],
      not c.needs_reauth or c.provider in ^ProviderConfig.oauth_provider_strings()
    )
  end

  @doc """
  The query for every integration the auto-pause may pause:
  `probeable_query/0` without those awaiting reconnection, whose owner has
  been told already.
  """
  @spec pausable_query() :: Ecto.Query.t()
  def pausable_query, do: where(probeable_query(), [c], not c.needs_reauth)

  @doc "Leaves out of `query` the integrations paused by the system (`SystemPause`)."
  @spec not_paused_by_system(Ecto.Queryable.t()) :: Ecto.Query.t()
  def not_paused_by_system(query), do: where(query, [c], is_nil(c.paused_by_system_at))

  @doc """
  Leaves out of `query` the integrations not synced until they are
  reconnected. One flagged only because its provider refused a booking
  (`WriteRefusal.only_problem?/1`) stays: it still reads, and its events still
  block its owner's time.
  """
  @spec still_reading(Ecto.Queryable.t()) :: Ecto.Query.t()
  def still_reading(query) do
    where(
      query,
      [c],
      not c.needs_reauth or
        (c.reauth_cause == :write_unauthorized and not is_nil(c.writes_refused_at))
    )
  end

  @doc """
  Leaves out of `query` the Google integrations awaiting reconnection because
  Google said their grant has expired or was revoked. Google never accepts such
  a grant again, so asking it brings the same refusal every time until the
  owner reconnects.

  Narrow on purpose. An integration flagged for any other cause may still hold
  a working grant, and Microsoft's answer is not as final: its refresh tokens
  have to be used to be kept alive.
  """
  @spec without_expired_google_grants(Ecto.Queryable.t()) :: Ecto.Query.t()
  def without_expired_google_grants(query) do
    where(
      query,
      [c],
      c.provider != "google" or not c.needs_reauth or is_nil(c.reauth_cause) or
        c.reauth_cause != :expired_grant
    )
  end

  @doc """
  The next page of active integrations that still read (`still_reading/1`)
  and are not paused by the system (`SystemPause`), in id order: at most
  `limit` of them with an id above `after_id` (`0` for the first page).
  Credentials are left encrypted, as for `list_all_active/0`.

  An account waiting to be deleted is left out until restored, so nothing
  flags its calendars or emails its owner meanwhile.

  Each page is its own short query, so a caller can act on one page (enqueue
  jobs, say) before reading the next without holding a transaction open
  across the whole walk.
  """
  @spec list_active_page(non_neg_integer(), pos_integer()) :: [CalendarIntegrationSchema.t()]
  def list_active_page(after_id, limit) do
    CalendarIntegrationSchema
    |> not_paused_by_system()
    |> still_reading()
    |> join(:inner, [c], u in UserSchema, on: u.id == c.user_id)
    |> where([c], c.is_active == true and c.id > ^after_id)
    |> where([_c, u], is_nil(u.deletion_scheduled_at))
    |> order_by([c], asc: c.id)
    |> limit(^limit)
    |> Repo.all()
  end

  @doc """
  Gets all calendar integrations for a user (including inactive).

  A row whose credentials no longer decrypt is returned as stored, so the
  owner still sees it listed and can reconnect it.
  """
  @spec list_all_for_user(integer()) :: [CalendarIntegrationSchema.t()]
  def list_all_for_user(user_id) do
    user_id
    |> list_all_for_user_encrypted()
    |> Enum.map(&decrypt_if_readable/1)
  end

  @doc """
  Like `list_all_for_user/1`, but leaves the credentials encrypted. The caller
  decrypts each row itself (`CalendarIntegrationSchema.decrypt_credentials/1`)
  where it can handle a failure.
  """
  @spec list_all_for_user_encrypted(integer()) :: [CalendarIntegrationSchema.t()]
  def list_all_for_user_encrypted(user_id) do
    CalendarIntegrationSchema
    |> where([c], c.user_id == ^user_id)
    |> order_by([c], desc: c.is_active, asc: c.name)
    |> Repo.all()
  end

  @doc """
  Gets a single calendar integration by ID.
  WARNING: This function does not check user authorization.
  Use get_for_user/2 instead for secure access.

  Returns:

    * `{:ok, integration}` — found and credentials readable
    * `{:error, :not_found}` — no row with that ID
    * `{:error, :requires_reencryption, integration}` — found but one or more
      encrypted credentials cannot be decrypted with the current keyring (e.g.
      after SECRET_KEY_BASE rotation). The raw integration (without decrypted
      virtual fields) is included so callers can flag `needs_reauth` without
      needing to re-query.

  Callers must handle the `{:error, :requires_reencryption, integration}`
  clause as well as `{:ok, _}` and `{:error, :not_found}`, and route it to
  `Tymeslot.Workers.ReauthOutcome.handle_reauth_required/2` (for background
  workers) or surface a reconnect prompt (for the web layer).
  """
  @spec get(integer()) ::
          {:ok, CalendarIntegrationSchema.t()}
          | {:error, :not_found}
          | {:error, :requires_reencryption, CalendarIntegrationSchema.t()}
  def get(id) do
    CalendarIntegrationSchema
    |> Repo.get(id)
    |> fetch_decrypted()
  end

  @doc """
  Gets a calendar integration by ID for a specific user.
  This is the secure version that checks user authorization.

  Returns:

    * `{:ok, integration}` — found and credentials readable
    * `{:error, :not_found}` — no row with that ID for this user
    * `{:error, :requires_reencryption, integration}` — as for `get/1`

  Callers that only need a two-outcome shape should use
  `Calendar.IntegrationLookup.fetch_integration_for_user/2`, which silently flags the
  integration on `:requires_reencryption` and collapses it to
  `{:error, :not_found}`.
  """
  @spec get_for_user(integer(), integer()) ::
          {:ok, CalendarIntegrationSchema.t()}
          | {:error, :not_found}
          | {:error, :requires_reencryption, CalendarIntegrationSchema.t()}
  def get_for_user(id, user_id) do
    CalendarIntegrationSchema
    |> where([c], c.id == ^id and c.user_id == ^user_id)
    |> Repo.one()
    |> fetch_decrypted()
  end

  @doc """
  As `get_for_user/2`, but an integration whose credentials no longer decrypt
  is `{:ok, integration}` too, as stored: its virtual credential fields are
  nil. For what repairs or removes the integration, which must not depend on
  reading it.
  """
  @spec get_stored_for_user(integer(), integer()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, :not_found}
  def get_stored_for_user(id, user_id) do
    CalendarIntegrationSchema
    |> where([c], c.id == ^id and c.user_id == ^user_id)
    |> Repo.one()
    |> fetch_readable()
  end

  @doc """
  Gets a calendar integration by user ID and provider.
  Returns {:ok, integration} if found, {:error, :not_found} otherwise.

  This and the two account lookups below find the row a reconnection is
  about to overwrite, so a row whose credentials no longer decrypt is
  returned as stored rather than raising.
  """
  @spec get_by_user_and_provider(integer(), String.t()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, :not_found}
  def get_by_user_and_provider(user_id, provider) do
    CalendarIntegrationSchema
    |> where([c], c.user_id == ^user_id and c.provider == ^provider)
    |> limit(1)
    |> Repo.one()
    |> fetch_readable()
  end

  @doc """
  Finds an active calendar integration by provider and account ID for a user.
  """
  @spec get_by_account_for_user(integer(), String.t(), String.t()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, :not_found}
  def get_by_account_for_user(user_id, provider, provider_account_id)
      when is_integer(user_id) and is_binary(provider) and is_binary(provider_account_id) do
    CalendarIntegrationSchema
    |> where(
      [c],
      c.user_id == ^user_id and
        c.provider == ^provider and
        c.provider_account_id == ^provider_account_id and
        c.is_active == true
    )
    |> limit(1)
    |> Repo.one()
    |> fetch_readable()
  end

  @doc """
  Whether a user other than `user_id` has a calendar of `provider` on the
  external account `provider_account_id` that still holds a token, active or
  not.
  """
  @spec account_held_by_other_user?(String.t(), String.t(), integer()) :: boolean()
  def account_held_by_other_user?(provider, provider_account_id, user_id)
      when is_binary(provider) and is_binary(provider_account_id) and is_integer(user_id) do
    CalendarIntegrationSchema
    |> where([c], c.provider == ^provider and c.provider_account_id == ^provider_account_id)
    |> where([c], c.user_id != ^user_id)
    |> where([c], not is_nil(c.refresh_token_encrypted) or not is_nil(c.access_token_encrypted))
    |> Repo.exists?()
  end

  @doc """
  Whether `user_id`'s own integrations of `provider` hold a token on the
  external account `provider_account_id`, or may: one that never recorded its
  account counts.
  """
  @spec account_held_by_owner?(String.t(), String.t(), integer()) :: boolean()
  def account_held_by_owner?(provider, provider_account_id, user_id)
      when is_binary(provider) and is_binary(provider_account_id) and is_integer(user_id) do
    CalendarIntegrationSchema
    |> where([c], c.provider == ^provider and c.user_id == ^user_id)
    |> where(
      [c],
      c.provider_account_id == ^provider_account_id or is_nil(c.provider_account_id)
    )
    |> where([c], not is_nil(c.refresh_token_encrypted) or not is_nil(c.access_token_encrypted))
    |> Repo.exists?()
  end

  @doc """
  Finds any calendar integration (active or inactive) by provider and account ID for a user.
  Used to detect inactive duplicates before creating a new row.
  """
  @spec get_any_by_account_for_user(integer(), String.t(), String.t()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, :not_found}
  def get_any_by_account_for_user(user_id, provider, provider_account_id)
      when is_integer(user_id) and is_binary(provider) and is_binary(provider_account_id) do
    CalendarIntegrationSchema
    |> where(
      [c],
      c.user_id == ^user_id and
        c.provider == ^provider and
        c.provider_account_id == ^provider_account_id
    )
    |> order_by([c], desc: c.is_active)
    |> limit(1)
    |> Repo.one()
    |> fetch_readable()
  end

  @doc "Counts the user's calendar integrations, active or not."
  @spec count_for_user(pos_integer()) :: non_neg_integer()
  def count_for_user(user_id) do
    CalendarIntegrationSchema
    |> where([c], c.user_id == ^user_id)
    |> Repo.aggregate(:count)
  end

  @doc """
  Creates a new calendar integration.
  """
  @spec create(map()) :: {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def create(attrs) do
    %CalendarIntegrationSchema{}
    |> CalendarIntegrationSchema.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Updates a calendar integration, leaving any outstanding `needs_reauth` flag
  in place.

  Background writers (token refresh, sync bookkeeping) must use this. To clear
  the flag, the caller must say so explicitly via `update_credentials/2`.
  """
  @spec update(CalendarIntegrationSchema.t(), map()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def update(%CalendarIntegrationSchema{} = integration, attrs) do
    integration
    |> CalendarIntegrationSchema.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Updates a calendar integration with credentials its owner has just supplied,
  clearing `needs_reauth`, its cause, the `sync_error` that explained it, a
  refused booking (`WriteRefusal`) and a pause by the system (`SystemPause`). A
  failure after the reconnect that records no reason of its own (a refused
  bulk deletion, or any failure of a provider whose sync workers do not write
  one) would otherwise show the old reason on the card again.

  Only reconnect paths may use this: an OAuth callback, or a CalDAV credential
  form. It cannot be inferred from the changeset instead, because credentials
  are encrypted with a fresh nonce per write (`Tymeslot.Security.Encryption`),
  so the ciphertext differs on every update whether or not the credential
  itself changed — "an encrypted field changed" carries no information about
  who supplied it. Inferring it meant the hourly background token refresh
  cleared reauth flags raised by unrelated failures, putting broken
  integrations back into the sync sweep every hour.
  """
  @spec update_credentials(CalendarIntegrationSchema.t(), map()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def update_credentials(%CalendarIntegrationSchema{} = integration, attrs) do
    integration
    |> CalendarIntegrationSchema.changeset(attrs)
    |> Changeset.put_change(:needs_reauth, false)
    |> Changeset.put_change(:reauth_cause, nil)
    |> Changeset.put_change(:writes_refused_at, nil)
    |> Changeset.put_change(:writes_refused_calendar_id, nil)
    |> Changeset.put_change(:sync_error, nil)
    |> Changeset.put_change(:paused_by_system_at, nil)
    |> Repo.update()
  end

  @doc """
  Deletes a calendar integration.
  """
  @spec delete(CalendarIntegrationSchema.t()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def delete(%CalendarIntegrationSchema{} = integration) do
    Repo.delete(integration)
  end

  @doc """
  Clears the reconnection flag and the error that accompanied it, for a sync
  cycle that read from the provider.

  A cycle that completed disproves every condition that sets the flag but one:
  rejected credentials, a booking calendar deleted at the provider, a CalDAV
  integration with no calendar selected. The exception is a booking Google or
  Outlook refused, which `WriteRefusal.uphold/1` answers for before this is
  called. Left set, the flag keeps the integration out of
  booking indefinitely (`BookingIntegrationResolver.booking_target?/1` requires
  `needs_reauth: false`) however well it is syncing, and nothing but the owner
  reconnecting by hand ever clears it.

  This is deliberately narrower than it looks: a *successful token refresh*
  must not clear it, because a fresh token says nothing about a deleted
  calendar — see `Calendar.Auth.Tokens.maybe_clear_sync_error/2`. Only a sync
  that actually read the calendar carries the proof.

  `sync_error` is set to `notice` rather than cleared when the cycle
  completed with something still to tell the owner (a mailbox it lists that
  refused its read).

  Ecto skips the statement entirely when no field has changed, so the
  overwhelming majority of cycles cost nothing here.
  """
  @spec clear_reauth_flag(CalendarIntegrationSchema.t(), String.t() | nil) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def clear_reauth_flag(%CalendarIntegrationSchema{} = integration, notice \\ nil) do
    integration
    |> Changeset.change(%{sync_error: notice, needs_reauth: false, reauth_cause: nil})
    |> Repo.update()
  end

  @doc """
  Updates the sync error message.
  """
  @spec mark_sync_error(CalendarIntegrationSchema.t(), String.t()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def mark_sync_error(%CalendarIntegrationSchema{} = integration, error_message) do
    integration
    |> Changeset.change(%{
      sync_error: error_message
    })
    # A sync can outlive its integration: an error recorded after the row was
    # deleted is an `{:error, changeset}`, not a crash of the job reporting it.
    |> Repo.update(stale_error_field: :id)
  end

  @doc "Whether the calendar integration `id` still exists."
  @spec exists?(integer()) :: boolean()
  def exists?(id), do: Repo.exists?(from(i in CalendarIntegrationSchema, where: i.id == ^id))

  @doc """
  Flags an integration as needing reauthentication, for `cause`, and records
  `message` as its sync error, so the dashboard banner and the sync log stay
  consistent. Flagging it again replaces both with the latest diagnosis,
  except on a Google integration whose grant is gone: Google refuses every
  call from then on, and most callers can only tell that they were refused.
  Its `:expired_grant` and message stay until its owner reconnects it, so that
  nothing asks Google about it again (`without_expired_google_grants/1`).

  Whether this is a new flag is decided by the row, not by `integration`,
  which may be stale: of two concurrent flaggers, exactly one sees
  `newly_flagged?` true. Only a new flag stamps `reauth_flagged_at`, so
  re-flagging is not counted again by `count_reauth_flagged_by_provider/2`;
  the struct returned for it carries the time the row was first flagged.
  A Google or Outlook booking refused as `:write_unauthorized` is recorded in
  `writes_refused_at` as well, with the `writes_refused_calendar_id` that
  `integration` carries, and a later cause leaves both alone
  (`WriteRefusal.flag/1`).
  `{:error, :not_found}` when the row is gone.
  """
  @spec flag_needs_reauth(CalendarIntegrationSchema.t(), String.t(), Telemetry.reauth_cause()) ::
          {:ok, CalendarIntegrationSchema.t(), newly_flagged? :: boolean()}
          | {:error, :not_found}
  def flag_needs_reauth(
        %CalendarIntegrationSchema{id: id} = integration,
        message,
        cause \\ :other
      ) do
    now = DateTime.truncate(Clock.utc_now(), :second)
    row = where(CalendarIntegrationSchema, id: ^id)

    flag =
      [needs_reauth: true, reauth_cause: cause, sync_error: message, updated_at: now] ++
        write_refusal(integration, cause, now)

    case Repo.update_all(where(row, needs_reauth: false), set: [reauth_flagged_at: now] ++ flag) do
      {1, _rows} ->
        {:ok, struct(integration, [reauth_flagged_at: now] ++ flag), true}

      {0, _rows} ->
        reflag(integration, row, flag)
    end
  end

  defp write_refusal(%{provider: provider} = integration, :write_unauthorized, now) do
    if ProviderConfig.oauth_provider?(provider),
      do: [
        writes_refused_at: now,
        writes_refused_calendar_id: integration.writes_refused_calendar_id
      ],
      else: []
  end

  defp write_refusal(_integration, _cause, _now), do: []

  defp reflag(integration, row, flag) do
    diagnosable =
      if flag[:reauth_cause] == :expired_grant, do: row, else: without_expired_google_grants(row)

    recorded = [
      :needs_reauth,
      :reauth_cause,
      :writes_refused_at,
      :writes_refused_calendar_id,
      :sync_error,
      :reauth_flagged_at,
      :updated_at
    ]

    Repo.update_all(diagnosable, set: flag)

    case Repo.one(select(row, [c], map(c, ^recorded))) do
      nil -> {:error, :not_found}
      stored -> {:ok, struct(integration, stored), false}
    end
  end

  @doc """
  Which of `user_ids` have an active calendar integration awaiting
  reconnection, one paused by the system that is read live and so refuses
  every availability read (`SystemPause`), or one flagged for reconnection at
  or after `since` even if since reconnected or deactivated.

  An inactive integration is never read, so one still awaiting reconnection
  explains no refusal; deactivating keeps the flag, and counting it would
  hide its organiser for as long as it stays paused. A flag raised at or
  after `since` explains the refusals made while it was still read, and
  stops counting once `since` passes it. One flagged only because its
  provider refused a booking (`WriteRefusal.only_problem?/1`) still reads, so
  it explains none.
  """
  @spec user_ids_flagged_for_reauth([pos_integer()], DateTime.t()) :: MapSet.t(pos_integer())
  def user_ids_flagged_for_reauth([], _since), do: MapSet.new()

  def user_ids_flagged_for_reauth(user_ids, %DateTime{} = since) do
    CalendarIntegrationSchema
    |> where([c], c.user_id in ^user_ids)
    |> where(
      [c],
      (((c.needs_reauth and c.is_active) or c.reauth_flagged_at >= ^since) and
         (is_nil(c.writes_refused_at) or is_nil(c.reauth_cause) or
            c.reauth_cause != :write_unauthorized)) or
        (c.is_active and not is_nil(c.paused_by_system_at) and
           c.provider not in ^ProviderConfig.cached_availability_provider_strings())
    )
    |> distinct(true)
    |> select([c], c.user_id)
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  Counts the integrations newly flagged `needs_reauth` within `[from, to)`,
  per provider, whether or not the flag has since been cleared.
  """
  @spec count_reauth_flagged_by_provider(DateTime.t(), DateTime.t()) ::
          %{String.t() => pos_integer()}
  def count_reauth_flagged_by_provider(%DateTime{} = from, %DateTime{} = to) do
    CalendarIntegrationSchema
    |> where([c], c.reauth_flagged_at >= ^from and c.reauth_flagged_at < ^to)
    |> group_by([c], c.provider)
    |> select([c], {c.provider, count(c.id)})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  The integration's row as it stands now, credentials left encrypted, or nil
  once it is gone. For a change decided under a lock, which must act on the
  stored state rather than on a struct read before the lock was taken.
  """
  @spec reload(CalendarIntegrationSchema.t()) :: CalendarIntegrationSchema.t() | nil
  def reload(%CalendarIntegrationSchema{id: id}), do: Repo.get(CalendarIntegrationSchema, id)

  # The three-outcome lookup shape of `get/1` and `get_for_user/2`.
  defp fetch_decrypted(nil), do: {:error, :not_found}

  defp fetch_decrypted(integration) do
    case CalendarIntegrationSchema.decryption_status(integration) do
      :ok -> {:ok, CalendarIntegrationSchema.decrypt_credentials(integration)}
      :requires_reencryption -> {:error, :requires_reencryption, integration}
    end
  end

  # The two-outcome lookup shape: an unreadable row is returned as stored.
  defp fetch_readable(nil), do: {:error, :not_found}
  defp fetch_readable(integration), do: {:ok, decrypt_if_readable(integration)}

  defp decrypt_if_readable(integration) do
    case CalendarIntegrationSchema.decryption_status(integration) do
      :ok -> CalendarIntegrationSchema.decrypt_credentials(integration)
      :requires_reencryption -> integration
    end
  end

  @doc """
  Whether this integration belongs to this user.

  An ownership check and nothing more, for callers that act on an integration
  without needing to read it. `get_for_user/2` decrypts credentials and can
  answer `{:error, :requires_reencryption}`, neither of which a display-only
  change such as recolouring should have to care about or be blocked by.
  """
  @spec owned_by?(integer() | any(), integer() | any()) :: boolean()
  def owned_by?(id, user_id) when is_integer(id) and is_integer(user_id) do
    CalendarIntegrationSchema
    |> where([c], c.id == ^id and c.user_id == ^user_id)
    |> Repo.exists?()
  end

  def owned_by?(_id, _user_id), do: false

  @doc """
  Checks whether the user already has a default booking calendar set.
  """
  @spec user_has_default_booking_calendar?(integer()) :: boolean()
  def user_has_default_booking_calendar?(user_id) do
    Repo.exists?(
      from(ci in CalendarIntegrationSchema,
        where: ci.user_id == ^user_id and not is_nil(ci.default_booking_calendar_id)
      )
    )
  end

  @doc "Updates the sync state fields for an integration."
  @spec update_sync_state(CalendarIntegrationSchema.t(), map()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t()}
  def update_sync_state(integration, attrs) when is_map(attrs) do
    integration
    |> CalendarIntegrationSchema.bookkeeping_changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Stores the sync token Google ended a read of `integration`'s booking
  calendar with, unless bookings have moved to another calendar, or the
  integration to another account, since `integration` was read: a token is only
  good for the calendar it came from.
  """
  @spec put_google_sync_token(CalendarIntegrationSchema.t(), String.t()) :: :ok
  def put_google_sync_token(%CalendarIntegrationSchema{} = integration, token) do
    CalendarIntegrationSchema
    |> where([c], c.id == ^integration.id)
    |> where(
      [c],
      fragment(
        "? IS NOT DISTINCT FROM ?",
        c.default_booking_calendar_id,
        type(^integration.default_booking_calendar_id, :string)
      )
    )
    |> where(
      [c],
      fragment(
        "? IS NOT DISTINCT FROM ?",
        c.provider_account_id,
        type(^integration.provider_account_id, :string)
      )
    )
    |> Repo.update_all(set: [google_sync_token: token])

    :ok
  end
end
