defmodule Tymeslot.EmailSending.SendingIdentityQueries do
  @moduledoc """
  Owner-scoped sending identity persistence. Revision checks happen again at the
  write boundary after network tests finish, so stale tests cannot win edits.
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias Tymeslot.Clock
  alias Tymeslot.EmailSending.AccountProvider
  alias Tymeslot.EmailSending.Sender
  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.EmailSending.Settings
  alias Tymeslot.Repo

  @write_deadline_ms 250

  @doc "The bounded database budget for one status write, in milliseconds."
  @spec write_deadline_ms() :: pos_integer()
  def write_deadline_ms, do: @write_deadline_ms

  @doc "Returns the owner's settings, without decrypting credentials."
  @spec get_for_user(pos_integer()) :: SendingIdentitySchema.t() | nil
  def get_for_user(user_id), do: Repo.get_by(SendingIdentitySchema, user_id: user_id)

  @doc "The identity at exactly `revision`, or nil once it was changed or deleted."
  @spec get_revision(pos_integer(), pos_integer()) :: SendingIdentitySchema.t() | nil
  def get_revision(id, revision),
    do: Repo.get_by(SendingIdentitySchema, id: id, revision: revision)

  @doc """
  Stores refreshed token `columns` on the identity they were refreshed for.
  A refresh is not a change of configuration, so the revision stays: a bump
  would refuse every remaining copy of a booking's emails. An identity changed
  meanwhile keeps its own tokens, and the answer is `{:error, :stale}`.
  """
  @spec store_tokens(SendingIdentitySchema.t(), keyword()) :: :ok | {:error, :stale}
  def store_tokens(%SendingIdentitySchema{id: id, revision: revision}, columns) do
    query = from(s in SendingIdentitySchema, where: s.id == ^id and s.revision == ^revision)

    case Repo.update_all(query, set: columns) do
      {1, _rows} -> :ok
      {0, _rows} -> {:error, :stale}
    end
  end

  @doc """
  The `{id, revision}` of every account connected by `method` whose access
  token ran out between `dead_before` and `quiet_since`, or whose expiry is
  not known, switched on or off. An account already waiting for its owner to
  connect it again is left out: refreshing cannot bring it back.
  """
  @spec list_quiet_accounts(AccountProvider.method(), DateTime.t(), DateTime.t()) ::
          [Settings.version()]
  def list_quiet_accounts(method, dead_before, quiet_since) do
    Repo.all(
      from(s in SendingIdentitySchema,
        where:
          s.method == ^method and not is_nil(s.refresh_token_encrypted) and
            (is_nil(s.last_error) or s.last_error != "reconnect_required") and
            (is_nil(s.token_expires_at) or
               (s.token_expires_at > ^dead_before and s.token_expires_at <= ^quiet_since)),
        order_by: s.id,
        select: {s.id, s.revision}
      )
    )
  end

  @doc """
  Whether a user other than `user_id` sends through the account
  `provider_account_id` of `method`, switched on or off, and still holds its
  tokens.
  """
  @spec account_held_by_other_user?(AccountProvider.method(), String.t(), pos_integer()) ::
          boolean()
  def account_held_by_other_user?(method, provider_account_id, user_id) do
    Repo.exists?(
      from(s in SendingIdentitySchema,
        where:
          s.method == ^method and s.provider_account_id == ^provider_account_id and
            s.user_id != ^user_id and not is_nil(s.refresh_token_encrypted)
      )
    )
  end

  @doc """
  Forgets when the sender's access token expires, so that the next send
  refreshes it. For a token the provider refused before its time.
  """
  @spec expire_access_token(Sender.t()) :: :ok
  def expire_access_token(sender) do
    sender
    |> current_sender_query()
    |> Repo.update_all([set: [token_expires_at: nil]], status_options())

    :ok
  end

  @doc "Inserts a new tested configuration, translating a concurrent create to stale."
  @spec insert(Changeset.t()) :: {:ok, SendingIdentitySchema.t()} | {:error, term()}
  def insert(changeset) do
    case Repo.insert(changeset) do
      {:error, %Changeset{errors: errors} = invalid} ->
        if Keyword.has_key?(errors, :user_id), do: {:error, :stale}, else: {:error, invalid}

      result ->
        result
    end
  end

  @doc "Updates a loaded owner-scoped row only while its revision still matches."
  @spec update(Changeset.t()) :: {:ok, SendingIdentitySchema.t()} | {:error, term()}
  def update(changeset) do
    changeset
    |> Changeset.optimistic_lock(:revision)
    |> Repo.update(stale_error_field: :revision)
    |> stale_result()
  end

  @doc """
  Deletes only the owner's matching revision, including its stored
  credentials, and returns the row as it was.
  """
  @spec delete(pos_integer(), pos_integer(), pos_integer()) ::
          {:ok, SendingIdentitySchema.t()} | {:error, :stale}
  def delete(user_id, id, revision) do
    query =
      from(s in SendingIdentitySchema,
        where: s.user_id == ^user_id and s.id == ^id and s.revision == ^revision,
        select: s
      )

    case Repo.delete_all(query) do
      {1, [deleted]} -> {:ok, deleted}
      {0, []} -> {:error, :stale}
    end
  end

  @doc """
  Purges the next `limit` identities after `after_id`, in id order, that still
  hold a credential or a token, or are enabled: disables each, removes its
  credentials and tokens, its test evidence and its failure state, and bumps its revision, capped at
  `revision_ceiling` so a row at the ceiling stays unusable rather than
  growing. Rows are kept, so their host or account and From values survive.
  Returns the purged rows' `{id, user_id, method}`, in id order. One statement, so a concurrent
  owner save on any of these rows either wins first or goes stale.
  """
  @spec purge_credentials_batch(non_neg_integer(), pos_integer(), pos_integer()) ::
          [{pos_integer(), pos_integer(), atom()}]
  def purge_credentials_batch(after_id, limit, revision_ceiling) do
    batch = after_id |> purgeable_batch(limit) |> select([s], s.id) |> lock("FOR UPDATE")

    purge =
      from(s in SendingIdentitySchema,
        where: s.id in subquery(batch),
        select: {s.id, s.user_id, s.method},
        update: [
          set: [
            enabled: false,
            username_encrypted: nil,
            password_encrypted: nil,
            access_token_encrypted: nil,
            refresh_token_encrypted: nil,
            token_expires_at: nil,
            tested_revision: nil,
            tested_at: nil,
            last_error: nil,
            last_failed_at: nil,
            failing_notice_owed: false,
            revision: fragment("LEAST(? + 1, ?)", s.revision, ^revision_ceiling),
            updated_at: ^Clock.utc_now()
          ]
        ]
      )

    {_count, purged} = Repo.update_all(purge, [])
    Enum.sort(purged)
  end

  @doc """
  The identities `purge_credentials_batch/3` would purge next that hold the
  tokens of an account connected by `method`, in id order.
  """
  @spec list_purgeable_accounts(AccountProvider.method(), non_neg_integer(), pos_integer()) ::
          [SendingIdentitySchema.t()]
  def list_purgeable_accounts(method, after_id, limit) do
    after_id
    |> purgeable_batch(limit)
    |> Repo.all()
    |> Enum.filter(&(&1.method == method and not is_nil(&1.refresh_token_encrypted)))
  end

  defp purgeable_batch(after_id, limit) do
    from(s in SendingIdentitySchema,
      where:
        s.id > ^after_id and
          (s.enabled or not is_nil(s.username_encrypted) or not is_nil(s.password_encrypted) or
             not is_nil(s.access_token_encrypted) or not is_nil(s.refresh_token_encrypted)),
      order_by: s.id,
      limit: ^limit
    )
  end

  @doc """
  Records an already sanitised failure `code` only against the selected
  enabled, tested revision.

  An identity that is already failing is updated at most once per five
  minutes, or at once when the reason changes. A healthy identity (no
  `last_error`) becomes failing and owes its owner a notice
  (`failing_notice_owed`), a debt that stays recorded until a notice is
  claimed or a success clears it. Of two concurrent first failures only one
  sees the healthy row.

  Returns `{:recorded, owed?, notified_at}` from the written row, or
  `:unchanged` when nothing was written: a coalesced repeat, or a sender that
  no longer matches the saved row. These operational fields do not change
  configuration revisions or test evidence, so reporting the first failed
  copy cannot invalidate its remaining copies.

  The common case, an identity already failing, is one statement and no
  transaction.
  """
  @spec record_failure(Sender.t(), String.t(), DateTime.t()) ::
          {:recorded, boolean(), DateTime.t() | nil} | :unchanged
  def record_failure(sender, code, now) do
    cutoff = DateTime.add(now, -5, :minute)

    repeated =
      sender
      |> current_sender_query()
      |> where(
        [s],
        not is_nil(s.last_error) and
          (s.last_error != ^code or is_nil(s.last_failed_at) or s.last_failed_at <= ^cutoff)
      )

    with :unchanged <- write_failure(repeated, last_error: code, last_failed_at: now) do
      sender
      |> current_sender_query()
      |> where([s], is_nil(s.last_error))
      |> write_failure(last_error: code, last_failed_at: now, failing_notice_owed: true)
    end
  end

  defp write_failure(query, changes) do
    written =
      query
      |> select([s], {s.failing_notice_owed, s.failing_notified_at})
      |> Repo.update_all([set: changes], status_options())

    case written do
      {1, [{owed, notified_at}]} -> {:recorded, owed, notified_at}
      {0, []} -> :unchanged
    end
  end

  @doc """
  Records that the account of `identity`, switched off at the revision given,
  has to be connected again. It owes its owner no notice, as nothing is sent
  through it. Switched on or changed meanwhile, the identity is left as it is.
  """
  @spec record_dead_grant_while_off(SendingIdentitySchema.t(), DateTime.t()) :: :ok
  def record_dead_grant_while_off(%SendingIdentitySchema{id: id, revision: revision}, now) do
    Repo.update_all(
      from(s in SendingIdentitySchema,
        where: s.id == ^id and s.revision == ^revision and not s.enabled
      ),
      set: [last_error: "reconnect_required", last_failed_at: now]
    )

    :ok
  end

  @doc """
  Claims the owner's owed failing-sender notice: true, with the debt settled
  and the claim stamped at `now`, when a notice is owed and none was claimed
  after `cutoff`. Run inside `with_status_write/1` with the notice's insert.
  """
  @spec claim_failing_notice(Sender.t(), DateTime.t(), DateTime.t()) :: boolean()
  def claim_failing_notice(sender, cutoff, now) do
    query =
      from(s in SendingIdentitySchema,
        where:
          s.user_id == ^sender.owner_id and s.id == ^sender.settings_id and
            s.failing_notice_owed and
            (is_nil(s.failing_notified_at) or s.failing_notified_at <= ^cutoff)
      )

    {count, _rows} =
      Repo.update_all(
        query,
        [set: [failing_notice_owed: false, failing_notified_at: now]],
        status_options()
      )

    count == 1
  end

  @doc """
  Runs `fun` in one bounded status transaction, rolling back on
  `Repo.rollback/1`. Raises instead of waiting when the pool is saturated.
  """
  @spec with_status_write((-> result)) :: {:ok, result} | {:error, term()} when result: var
  def with_status_write(fun), do: Repo.transaction(fun, status_options())

  @doc """
  Clears a recorded account failure, and any notice it still owed, after
  actual relay acceptance, without revision changes.
  """
  @spec clear_failure(Sender.t()) :: :ok
  def clear_failure(sender) do
    sender
    |> current_sender_query()
    |> where([s], not is_nil(s.last_error))
    |> Repo.update_all(
      [set: [last_error: nil, last_failed_at: nil, failing_notice_owed: false]],
      status_options()
    )

    :ok
  end

  defp current_sender_query(sender) do
    from(s in SendingIdentitySchema,
      where:
        s.user_id == ^sender.owner_id and s.id == ^sender.settings_id and
          s.revision == ^sender.revision and s.enabled and s.tested_revision == s.revision and
          not is_nil(s.tested_at) and s.from_name == ^sender.from_name and
          s.from_address == ^sender.from_address
    )
  end

  # Status follows SMTP acceptance but precedes the recipient's durable claim.
  # Never queue for a pool connection or consume its normal 15-second timeout:
  # EmailWorker budgets this extra bound for every recipient, including calendar
  # updates whose recipient count can exceed the booking and poll limits. A
  # saturated pool raises instead, and the write (with any notice) is skipped.
  defp status_options do
    timeout = @write_deadline_ms

    [
      queue: false,
      timeout: timeout,
      deadline: System.monotonic_time(:millisecond) + timeout
    ]
  end

  defp stale_result({:error, %Changeset{errors: errors} = invalid}) do
    if Keyword.has_key?(errors, :revision), do: {:error, :stale}, else: {:error, invalid}
  end

  defp stale_result(result), do: result
end
