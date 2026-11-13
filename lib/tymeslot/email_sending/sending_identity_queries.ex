defmodule Tymeslot.EmailSending.SendingIdentityQueries do
  @moduledoc """
  Owner-scoped SMTP settings persistence. Revision checks happen again at the
  write boundary after network tests finish, so stale tests cannot win edits.
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias Tymeslot.EmailSending.DeliveryStatus
  alias Tymeslot.EmailSending.Sender
  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.Repo

  @doc "Returns the owner's settings, without decrypting credentials."
  @spec get_for_user(pos_integer()) :: SendingIdentitySchema.t() | nil
  def get_for_user(user_id), do: Repo.get_by(SendingIdentitySchema, user_id: user_id)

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

  @doc "Deletes only the owner's matching revision, including its stored credentials."
  @spec delete(pos_integer(), pos_integer(), pos_integer()) :: :ok | {:error, :stale}
  def delete(user_id, id, revision) do
    query =
      from(s in SendingIdentitySchema,
        where: s.user_id == ^user_id and s.id == ^id and s.revision == ^revision
      )

    case Repo.delete_all(query) do
      {1, _deleted_rows} -> :ok
      {0, _deleted_rows} -> {:error, :stale}
    end
  end

  @doc """
  Records a failure only against the selected enabled, tested SMTP revision.

  Returns `:failing` when this failure is the first since the identity was
  last healthy (it had no `last_error`), and `:ok` otherwise, including when
  the sender no longer matches the saved row. Of two concurrent first failures
  only one sees the healthy row.

  Repeated failures update at most once per five minutes, or at once when the
  reason changes. These operational fields do not change configuration
  revisions or test evidence, so reporting the first failed copy cannot
  invalidate its remaining copies. `opts` are the bounded status write's repo
  options (`DeliveryStatus.repo_options/0`).
  """
  @spec record_failure(Sender.t(), String.t(), DateTime.t(), keyword()) :: :failing | :ok
  def record_failure(sender, code, now, opts) do
    code = DeliveryStatus.sanitize(code)
    changes = [set: [last_error: code, last_failed_at: now]]

    case sender
         |> current_sender_query()
         |> where([s], is_nil(s.last_error))
         |> Repo.update_all(changes, opts) do
      {1, _rows} -> :failing
      {0, _rows} -> record_repeated_failure(sender, code, now, changes, opts)
    end
  end

  defp record_repeated_failure(sender, code, now, changes, opts) do
    cutoff = DateTime.add(now, -5, :minute)

    sender
    |> current_sender_query()
    |> where(
      [s],
      s.last_error != ^code or is_nil(s.last_failed_at) or s.last_failed_at <= ^cutoff
    )
    |> Repo.update_all(changes, opts)

    :ok
  end

  @doc """
  Claims the owner's failing-sender notice: true, and the claim stamped, when
  no notice was claimed within the last `window_hours` hours.
  """
  @spec claim_failing_notice(Sender.t(), DateTime.t(), pos_integer(), keyword()) :: boolean()
  def claim_failing_notice(sender, now, window_hours, opts) do
    cutoff = DateTime.add(now, -window_hours, :hour)

    query =
      from(s in SendingIdentitySchema,
        where:
          s.user_id == ^sender.owner_id and s.id == ^sender.settings_id and
            (is_nil(s.failing_notified_at) or s.failing_notified_at <= ^cutoff)
      )

    {count, _rows} = Repo.update_all(query, [set: [failing_notified_at: now]], opts)

    count == 1
  end

  @doc "Clears a recorded account failure after actual relay acceptance, without revision changes."
  @spec clear_failure(Sender.t()) :: :ok
  def clear_failure(sender) do
    sender
    |> current_sender_query()
    |> where([s], not is_nil(s.last_error))
    |> Repo.update_all([set: [last_error: nil, last_failed_at: nil]], DeliveryStatus.repo_options())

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

  defp stale_result({:error, %Changeset{errors: errors} = invalid}) do
    if Keyword.has_key?(errors, :revision), do: {:error, :stale}, else: {:error, invalid}
  end

  defp stale_result(result), do: result
end
