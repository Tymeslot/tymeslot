defmodule Tymeslot.Auth.UserQueries do
  @moduledoc """
  Queries over the `users` table for accounts and credentials: lookups by id,
  email and provider identity, account creation, password, locale and activity
  writes, and email availability checks.

  Admin-role queries live in `Tymeslot.Auth.AdminUserQueries`; onboarding
  writes in `Tymeslot.Onboarding.OnboardingQueries`.
  """
  import Ecto.Query, warn: false

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Jobs.ObanJobQueries
  alias Tymeslot.Locales
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Repo

  @doc """
  Gets a single user.
  Returns {:ok, user} if found, {:error, :not_found} otherwise.
  """
  @spec get_user(integer()) :: {:ok, UserSchema.t()} | {:error, :not_found}
  def get_user(id) do
    case Repo.get(UserSchema, id) do
      nil -> {:error, :not_found}
      user -> {:ok, user}
    end
  end

  @doc """
  Gets a single user and locks their row (`FOR UPDATE`) until the enclosing
  transaction ends. Must be called inside `Repo.transaction/1`.
  """
  @spec get_user_for_update(integer()) :: {:ok, UserSchema.t()} | {:error, :not_found}
  def get_user_for_update(id) do
    case Repo.one(from(u in UserSchema, where: u.id == ^id, lock: "FOR UPDATE")) do
      nil -> {:error, :not_found}
      user -> {:ok, user}
    end
  end

  @doc """
  Gets a single user with the profile preloaded.

  Same contract as `get_user/1`. Used by the email worker handlers, which need
  `profile.full_name` to greet the recipient by name.
  """
  @spec get_user_with_profile(integer()) :: {:ok, UserSchema.t()} | {:error, :not_found}
  def get_user_with_profile(id) do
    case Repo.get(UserSchema, id) do
      nil -> {:error, :not_found}
      user -> {:ok, Repo.preload(user, :profile)}
    end
  end

  @doc """
  Gets a user by email.
  Returns {:ok, user} if found, {:error, :not_found} otherwise.

  Accepts an optional `repo` argument for use within transactions.
  """
  @spec get_user_by_email(String.t(), module()) ::
          {:ok, UserSchema.t()} | {:error, :not_found}
  def get_user_by_email(email, repo \\ Repo) when is_binary(email) do
    normalised = email |> String.trim() |> String.downcase()

    case repo.get_by(UserSchema, email: normalised) do
      nil -> {:error, :not_found}
      user -> {:ok, user}
    end
  end

  @doc """
  Gets a user by provider and provider uid.
  Returns {:ok, user} if found, {:error, :not_found} otherwise.

  Accepts an optional `repo` argument for use within transactions.
  """
  @spec get_user_by_provider(String.t(), String.t(), module()) ::
          {:ok, UserSchema.t()} | {:error, :not_found}
  def get_user_by_provider(provider, provider_uid, repo \\ Repo)
      when is_binary(provider) and is_binary(provider_uid) do
    case repo.get_by(UserSchema, provider: provider, provider_uid: provider_uid) do
      nil -> {:error, :not_found}
      user -> {:ok, user}
    end
  end

  @doc """
  Gets a user by GitHub user ID.
  Returns {:ok, user} if found, {:error, :not_found} otherwise.

  When called without a repo, converts an integer ID to string for lookup.
  Accepts an optional `repo` argument for use within transactions (expects a string ID).
  """
  @spec get_user_by_github_id(integer() | String.t(), module()) ::
          {:ok, UserSchema.t()} | {:error, :not_found}
  def get_user_by_github_id(github_user_id, repo \\ Repo)

  def get_user_by_github_id(github_user_id, repo) when is_integer(github_user_id) do
    get_user_by_github_id(Integer.to_string(github_user_id), repo)
  end

  def get_user_by_github_id(github_user_id, repo) when is_binary(github_user_id) do
    case repo.get_by(UserSchema, github_user_id: github_user_id) do
      nil -> {:error, :not_found}
      user -> {:ok, user}
    end
  end

  @doc """
  Gets a user by Google user ID.
  Returns {:ok, user} if found, {:error, :not_found} otherwise.

  Accepts an optional `repo` argument for use within transactions.
  """
  @spec get_user_by_google_id(String.t(), module()) ::
          {:ok, UserSchema.t()} | {:error, :not_found}
  def get_user_by_google_id(google_user_id, repo \\ Repo) when is_binary(google_user_id) do
    case repo.get_by(UserSchema, google_user_id: google_user_id) do
      nil -> {:error, :not_found}
      user -> {:ok, user}
    end
  end

  @doc """
  Creates a user.

  Accepts an optional `repo` argument for use within transactions.
  """
  @spec create_user(map(), module()) :: {:ok, UserSchema.t()} | {:error, Changeset.t()}
  def create_user(attrs \\ %{}, repo \\ Repo) do
    %UserSchema{}
    |> UserSchema.registration_changeset(attrs)
    |> repo.insert()
  end

  @doc """
  Creates the account an admin invites: an address, with no password yet.
  """
  @spec create_invited_user(map()) :: {:ok, UserSchema.t()} | {:error, Changeset.t()}
  def create_invited_user(attrs) do
    %UserSchema{}
    |> UserSchema.invitation_changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Creates a user from social auth.

  Accepts an optional `repo` argument for use within transactions.
  """
  @spec create_social_user(map(), module()) :: {:ok, UserSchema.t()} | {:error, Changeset.t()}
  def create_social_user(attrs \\ %{}, repo \\ Repo) do
    %UserSchema{}
    |> UserSchema.social_registration_changeset(attrs)
    |> repo.insert()
  end

  @doc """
  Updates the user's interface language preference. Pass `nil` (or an empty
  string) to clear it and fall back to browser/session locale detection.
  """
  @spec update_user_locale(UserSchema.t(), String.t() | nil, module()) ::
          {:ok, UserSchema.t()} | {:error, Changeset.t()}
  def update_user_locale(%UserSchema{} = user, locale, repo \\ Repo) do
    user
    |> UserSchema.locale_changeset(%{locale: locale})
    |> repo.update()
  end

  @doc """
  Records the language the user's browser or session last asked for and
  returns the user carrying it. It never touches `locale`, the user's own
  choice.

  Does nothing for `nil`, for a language the interface is not offered in, or
  for the one already recorded, so it is cheap to call on every page load.
  Uses `update_all`, as `touch_last_active_at/1` does, so a visit does not
  bump `updated_at`.
  """
  @spec record_detected_locale(UserSchema.t(), String.t() | nil) :: UserSchema.t()
  def record_detected_locale(%UserSchema{detected_locale: recorded} = user, locale) do
    case Locales.acceptable(locale, :admin) do
      unchanged when unchanged in [nil, recorded] ->
        user

      detected ->
        query = from(u in UserSchema, where: u.id == ^user.id)
        Repo.update_all(query, set: [detected_locale: detected])
        %{user | detected_locale: detected}
    end
  end

  @doc """
  Deletes the given user row.

  Bare single-table delete. Callers needing the anonymise-then-delete
  transaction (required for tax-record retention, see
  `Tymeslot.Auth.AccountDeletion.Purge`) must use
  `Tymeslot.Auth.AccountDeletion.delete_account/1`
  rather than calling this directly.
  """
  @spec delete_user_row(UserSchema.t()) :: {:ok, UserSchema.t()} | {:error, Changeset.t()}
  def delete_user_row(%UserSchema{} = user) do
    Repo.delete(user)
  end

  @doc """
  Lists up to `limit` abandoned sign-ups: accounts still unverified and
  signed up before `cutoff`, oldest first, leaving out the ids in
  `excluded_ids` (accounts the deployment protects from the purge, such as
  paying subscribers), so a protected account never takes a place in the
  batch.

  An account sent a verification link since `cutoff` is left out, so a link its
  owner asked for recently still works when it is followed. So is an admin, an
  invited account (an admin made it and decides when it goes), and an account
  with a meeting still to come that nobody has cancelled: its booking page took
  that booking from a guest, so it goes only once the meeting is over. Nothing
  else is spared: no route gives an unverified account a session (a sign-in
  either verifies it, when a provider vouches for the email, or is refused and
  sent a fresh link), so one used under older rules is as locked out as one
  never used.
  """
  @spec list_stale_unverified_users(DateTime.t(), pos_integer(), [integer()]) :: [UserSchema.t()]
  def list_stale_unverified_users(%DateTime{} = cutoff, limit, excluded_ids \\ [])
      when is_list(excluded_ids) do
    cutoff
    |> stale_unverified_users()
    |> where([u], u.id not in ^excluded_ids)
    |> order_by([u], asc: u.inserted_at, asc: u.id)
    |> limit(^limit)
    |> Repo.all()
  end

  @doc """
  Whether user `id` still meets every condition of
  `list_stale_unverified_users/3` for `cutoff`: still unverified, not an admin,
  not invited, not sent a fresh link, and with no meeting still to come. Run
  under the row lock just before a purge deletes the account, it catches one
  that was verified, promoted or booked since the list was read.
  """
  @spec stale_unverified_user?(integer(), DateTime.t()) :: boolean()
  def stale_unverified_user?(id, %DateTime{} = cutoff) do
    cutoff
    |> stale_unverified_users()
    |> where([u], u.id == ^id)
    |> Repo.exists?()
  end

  defp stale_unverified_users(cutoff) do
    from(u in UserSchema, as: :user)
    |> where([u], is_nil(u.verified_at) and u.inserted_at < ^cutoff)
    |> where([u], is_nil(u.verification_sent_at) or u.verification_sent_at < ^cutoff)
    |> where([u], not u.is_admin)
    # An invited account was made by an admin, who decides when it goes.
    |> where([u], is_nil(u.invitation_sent_at))
    |> where([u], not exists(upcoming_meetings_of_user(DateTime.utc_now())))
  end

  defp upcoming_meetings_of_user(now) do
    MeetingState.where_not_terminal(
      from(m in MeetingSchema,
        where: m.organizer_user_id == parent_as(:user).id and m.end_time > ^now,
        select: 1
      )
    )
  end

  @doc """
  Updates a user's password with confirmation. Like every password change, it
  revokes any outstanding reset or email change token.
  """
  @spec update_user_password(UserSchema.t(), String.t(), String.t()) ::
          {:ok, UserSchema.t()} | {:error, Changeset.t()}
  def update_user_password(%UserSchema{} = user, new_password, new_password_confirmation) do
    user
    |> UserSchema.password_reset_changeset(%{
      password: new_password,
      password_confirmation: new_password_confirmation
    })
    |> Repo.update()
    |> UserSchema.drop_plaintext_password()
  end

  @doc """
  Stores `new_hash`, another hash of the same password, in place of
  `old_hash`. Does nothing when the account no longer holds `old_hash`, so it
  never undoes a password change made meanwhile.

  Uses `update_all`, so it does not bump `updated_at`.
  """
  @spec replace_password_hash(integer(), String.t(), String.t()) :: :ok
  def replace_password_hash(user_id, old_hash, new_hash) do
    query = from(u in UserSchema, where: u.id == ^user_id and u.password_hash == ^old_hash)
    Repo.update_all(query, set: [password_hash: new_hash])
    :ok
  end

  @doc """
  Stamps `last_active_at` with the current UTC time for the given user id.

  Called when a session is created (i.e. on login). Because sessions are
  short-lived and non-renewing, login time is a sufficient proxy for activity
  when measuring account inactivity. Uses `update_all` so it neither loads the
  user nor bumps `updated_at`.
  """
  @spec touch_last_active_at(integer()) :: :ok
  def touch_last_active_at(user_id) do
    query = from(u in UserSchema, where: u.id == ^user_id)
    Repo.update_all(query, set: [last_active_at: DateTime.utc_now(:second)])
    :ok
  end

  @doc """
  Stamps that the user acknowledged how sending from their own email server
  works, keeping the first time when it is already set, and returns the
  stored row.
  """
  @spec stamp_custom_sender_acknowledged(integer()) ::
          {:ok, UserSchema.t()} | {:error, :not_found}
  def stamp_custom_sender_acknowledged(user_id) when is_integer(user_id) do
    query =
      from(u in UserSchema,
        where: u.id == ^user_id and is_nil(u.custom_sender_acknowledged_at),
        select: u
      )

    case Repo.update_all(query, set: [custom_sender_acknowledged_at: DateTime.utc_now(:second)]) do
      {1, [updated]} -> {:ok, updated}
      {0, []} -> get_user(user_id)
    end
  end

  @doc """
  Whether any account, the caller's own included, signs in with `email`.
  """
  @spec email_registered?(String.t()) :: boolean()
  def email_registered?(email) when is_binary(email) do
    email = email |> String.trim() |> String.downcase()

    UserSchema
    |> where([u], u.email == ^email)
    |> Repo.exists?()
  end

  @doc """
  Marks the account as pending deletion: asked for at `requested_at`, to be
  deleted at `scheduled_at`. Both are truncated to the second the column
  stores.
  """
  @spec mark_deletion_scheduled(UserSchema.t(), DateTime.t(), DateTime.t()) ::
          {:ok, UserSchema.t()} | {:error, Changeset.t()}
  def mark_deletion_scheduled(%UserSchema{} = user, requested_at, scheduled_at) do
    user
    |> Changeset.change(
      deletion_requested_at: DateTime.truncate(requested_at, :second),
      deletion_scheduled_at: DateTime.truncate(scheduled_at, :second)
    )
    |> Repo.update()
  end

  @doc "Takes the account out of pending deletion."
  @spec clear_deletion_schedule(UserSchema.t()) ::
          {:ok, UserSchema.t()} | {:error, Changeset.t()}
  def clear_deletion_schedule(%UserSchema{} = user) do
    user
    |> Changeset.change(deletion_requested_at: nil, deletion_scheduled_at: nil)
    |> Repo.update()
  end

  @doc """
  Whether the account with this id is pending deletion. An unknown id is not.
  """
  @spec deletion_pending?(integer()) :: boolean()
  def deletion_pending?(user_id) when is_integer(user_id) do
    UserSchema
    |> where([u], u.id == ^user_id and not is_nil(u.deletion_scheduled_at))
    |> Repo.exists?()
  end

  @doc """
  Ids of up to `limit` accounts whose deletion was due at or before `now`,
  the longest overdue first.

  With `queued_worker` (an Oban worker module), accounts that already have an
  incomplete job of that worker are left out. Without it, the oldest `limit`
  accounts whose jobs are merely waiting or retrying would fill every call
  and starve the overdue accounts behind them.
  """
  @spec list_due_deletion_ids(DateTime.t(), pos_integer(), module() | nil) :: [integer()]
  def list_due_deletion_ids(%DateTime{} = now, limit, queued_worker \\ nil) do
    from(u in UserSchema, as: :user_row)
    |> where([u], u.deletion_scheduled_at <= ^now)
    |> without_incomplete_job(queued_worker)
    |> order_by([u], asc: u.deletion_scheduled_at, asc: u.id)
    |> limit(^limit)
    |> select([u], u.id)
    |> Repo.all()
  end

  defp without_incomplete_job(query, nil), do: query

  defp without_incomplete_job(query, worker),
    do: ObanJobQueries.without_incomplete_user_job(query, worker, :user_row)

  @doc """
  Of `ids`, those that still have a `users` row. User ids come from a
  sequence and are never reused, so an id missing here belonged to a deleted
  account.
  """
  @spec existing_ids([integer()]) :: [integer()]
  def existing_ids([]), do: []

  def existing_ids(ids) when is_list(ids) do
    UserSchema
    |> where([u], u.id in ^ids)
    |> select([u], u.id)
    |> Repo.all()
  end

  @doc """
  The ids of the accounts `compose` keeps. `compose` receives a query with
  `users` as its first binding and returns it filtered.
  """
  @spec list_ids_where((Ecto.Query.t() -> Ecto.Query.t())) :: [integer()]
  def list_ids_where(compose) when is_function(compose, 1) do
    from(u in UserSchema)
    |> compose.()
    |> select([u], u.id)
    |> Repo.all()
  end

  @doc "The number of accounts `compose` keeps, as for `list_ids_where/1`."
  @spec count_where((Ecto.Query.t() -> Ecto.Query.t())) :: non_neg_integer()
  def count_where(compose) when is_function(compose, 1) do
    from(u in UserSchema)
    |> compose.()
    |> Repo.aggregate(:count, :id)
  end
end
