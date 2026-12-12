defmodule Tymeslot.Polls.PollQueries do
  @moduledoc "Data access for polls."

  import Ecto.Query

  alias Tymeslot.Polls.PollSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.Token

  @preloads [time_slots: [], participants: [:votes]]

  # The public voting page additionally needs the confirmed meeting so it can
  # show the scheduled time once a poll has been confirmed.
  @voting_preloads [time_slots: [], participants: [:votes], confirmed_meeting: []]

  @doc """
  Fetches a poll by its public token, or nil. A draft has no link yet, so its
  token answers as if the poll did not exist.
  """
  @spec get_by_token(String.t()) :: PollSchema.t() | nil
  def get_by_token(token) when is_binary(token) do
    token_hash = Token.hash_token(token)

    PollSchema
    |> where([p], p.token_hash == ^token_hash and p.status != :draft)
    |> owner_not_pending_deletion()
    |> preload(^@voting_preloads)
    |> Repo.one()
  end

  @doc """
  Fetches a poll by id for email sending, with its host (user and profile),
  its slots and its participants' votes preloaded, the last two for the
  standings the host's emails carry.
  """
  @spec get_with_host(Ecto.UUID.t()) :: PollSchema.t() | nil
  def get_with_host(id) do
    PollSchema
    |> where([p], p.id == ^id)
    |> preload([:time_slots, user: :profile, participants: :votes])
    |> Repo.one()
  end

  @spec get_for_user(Ecto.UUID.t(), pos_integer()) :: PollSchema.t() | nil
  def get_for_user(id, user_id) do
    PollSchema
    |> where([p], p.id == ^id and p.user_id == ^user_id)
    |> preload(^@preloads)
    |> Repo.one()
  end

  @doc """
  Fetches a poll for its owner, locking the row for the surrounding transaction.

  Must be called inside `Repo.transaction/1`. Confirmation reads the poll's
  status and then writes it, so the read has to hold the row until the write
  commits; without the lock two concurrent confirms both see `:open` and both
  mint a meeting. Associations are preloaded by a second query rather than a
  join, because Postgres rejects `FOR UPDATE` against an outer-joined row.
  """
  @spec lock_for_user(Ecto.UUID.t(), pos_integer()) :: PollSchema.t() | nil
  def lock_for_user(id, user_id) do
    PollSchema
    |> where([p], p.id == ^id and p.user_id == ^user_id)
    |> lock("FOR UPDATE")
    |> Repo.one()
    |> preload_associations()
  end

  @doc """
  Reads poll `id` and holds it `FOR SHARE` until the caller's transaction
  ends, or returns nil.

  Must be called inside `Repo.transaction/1`. A participant's write takes it
  before locking their own row, the same order as `lock_for_user/2` and then
  participants on the host's side, so a host closing, editing or confirming
  the poll waits for the write in progress, and a write starting after the
  host's commits sees the poll as the host left it. Shared, so voters do not
  queue behind one another. No associations are loaded.
  """
  @spec lock_shared(Ecto.UUID.t()) :: PollSchema.t() | nil
  def lock_shared(id) do
    PollSchema
    |> where([p], p.id == ^id)
    |> lock("FOR SHARE")
    |> Repo.one()
  end

  defp preload_associations(nil), do: nil

  defp preload_associations(%PollSchema{} = poll),
    do: %PollSchema{} = Repo.preload(poll, @preloads)

  @spec list_for_user(pos_integer()) :: [PollSchema.t()]
  def list_for_user(user_id) do
    PollSchema
    |> where([p], p.user_id == ^user_id)
    |> order_by([p], desc: p.inserted_at)
    |> preload(^@preloads)
    |> Repo.all()
  end

  @doc """
  Counts the user's polls that are still collecting votes.

  Participants reach a poll by a link built from the host's username, so this
  is the count of invitations that a username change would strand. Confirmed
  and cancelled polls are excluded: nobody is being asked to open their link
  any more. So are drafts, whose link does not resolve until they are
  published.
  """
  @spec count_open_for_user(pos_integer()) :: non_neg_integer()
  def count_open_for_user(user_id) do
    PollSchema
    |> where([p], p.user_id == ^user_id and p.status == :open)
    |> Repo.aggregate(:count)
  end

  @doc "Counts the user's polls that are not yet over: drafts and open ones."
  @spec count_unfinished_for_user(pos_integer()) :: non_neg_integer()
  def count_unfinished_for_user(user_id) do
    PollSchema
    |> where([p], p.user_id == ^user_id and p.status in [:draft, :open])
    |> Repo.aggregate(:count)
  end

  @doc """
  Whether `poll_id` takes votes only from people its host invited, read from
  the database rather than from a struct that may predate the host's switch.
  """
  @spec invite_only?(Ecto.UUID.t()) :: boolean()
  def invite_only?(poll_id) do
    PollSchema
    |> where([p], p.id == ^poll_id and p.invite_only)
    |> Repo.exists?()
  end

  @doc """
  Whether `meeting_id` was confirmed from a poll. A meeting its host manages
  (`Tymeslot.Meetings.HostManaged`) comes either from a poll or from the
  host's own calendar; only the poll keeps a link to it.
  """
  @spec confirmed_meeting?(Ecto.UUID.t()) :: boolean()
  def confirmed_meeting?(meeting_id) do
    PollSchema
    |> where([p], p.confirmed_meeting_id == ^meeting_id)
    |> Repo.exists?()
  end

  @spec insert(Ecto.Changeset.t()) :: {:ok, PollSchema.t()} | {:error, Ecto.Changeset.t()}
  def insert(changeset), do: Repo.insert(changeset)

  @spec update(Ecto.Changeset.t()) :: {:ok, PollSchema.t()} | {:error, Ecto.Changeset.t()}
  def update(changeset), do: Repo.update(changeset)

  @doc """
  Records that the host has been told of the votes before `cutoff`. Never moves
  the mark back, however a concurrent nudge and update interleave: the
  comparison is made by the database, not against a struct that may be stale.
  """
  @spec mark_vote_digest_sent(Ecto.UUID.t(), DateTime.t()) :: :ok
  def mark_vote_digest_sent(poll_id, cutoff) do
    cutoff = DateTime.truncate(cutoff, :second)

    PollSchema
    |> where(
      [p],
      p.id == ^poll_id and (is_nil(p.vote_digest_sent_at) or p.vote_digest_sent_at < ^cutoff)
    )
    |> Repo.update_all(set: [vote_digest_sent_at: cutoff])

    :ok
  end

  @doc "Deletes a poll; its slots, participants and votes go with it."
  @spec delete(PollSchema.t()) :: {:ok, PollSchema.t()} | {:error, Ecto.Changeset.t()}
  def delete(poll), do: Repo.delete(poll)

  # A host whose account waits to be deleted is frozen: their poll's public
  # token answers as if the poll did not exist.
  defp owner_not_pending_deletion(query) do
    from(p in query, join: u in assoc(p, :user), where: is_nil(u.deletion_scheduled_at))
  end
end
