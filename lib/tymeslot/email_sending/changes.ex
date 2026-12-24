defmodule Tymeslot.EmailSending.Changes do
  @moduledoc """
  Writes an owner's change to their sending identity and, in the same
  transaction, schedules the email telling them about it, so a change never
  commits without its notice. Which changes are announced, and which need a
  recent sign-in, is one decision: `Tymeslot.EmailSending`'s moduledoc states
  the rule.
  """

  alias Ecto.Changeset
  alias Tymeslot.Auth
  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.EmailSending.{GrantRevocation, SendingIdentityQueries, SendingIdentitySchema}
  alias Tymeslot.Repo

  @type change :: String.t() | nil
  @type written :: {:ok, SendingIdentitySchema.t()} | {:error, term()}

  # Edits the owner is not emailed about: the display name cannot redirect
  # mail or credentials anywhere. Every other field notifies, including any
  # added to the schema later, so a new field cannot change silently.
  @silent_fields [:from_name]

  @doc """
  Refuses `change` without a recent sign-in. A change the owner is emailed
  about could send their mail or credentials elsewhere; `nil` (a display-name
  edit, or none) cannot.
  """
  @spec require_recent_auth(change(), pos_integer(), keyword()) ::
          :ok | {:error, :reauthentication_required}
  def require_recent_auth(nil, _user_id, _opts), do: :ok

  def require_recent_auth(_change, user_id, opts),
    do: Auth.require_recent_authentication(user_id, opts[:session_token])

  @doc """
  Which change a tested save makes: `nil` for a display-name-only edit, or a
  save that changes nothing. Connecting an account always counts, even the
  one already connected, since it brings new tokens.
  """
  @spec saved_change(SendingIdentitySchema.t(), Changeset.t()) :: change()
  def saved_change(%SendingIdentitySchema{id: nil}, _changeset), do: "added"

  def saved_change(_settings, changeset) do
    notified = SendingIdentitySchema.fields() -- @silent_fields
    connected? = Changeset.get_field(changeset, :method) != :smtp

    if connected? or Enum.any?(notified, &Changeset.changed?(changeset, &1)), do: "updated"
  end

  @doc """
  Which change switching `settings` to `enabled` makes. Re-enabling an enabled
  identity, or disabling a disabled one, changes nothing.
  """
  @spec lifecycle_change(SendingIdentitySchema.t(), boolean()) :: change()
  def lifecycle_change(%SendingIdentitySchema{enabled: enabled}, enabled), do: nil
  def lifecycle_change(_settings, true), do: "enabled"
  def lifecycle_change(_settings, false), do: "disabled"

  @doc """
  Saves the tested `changeset` over `settings` as a new tested revision.

  A save that leaves the identity switched off holds its notice for the
  activation that usually follows. Replacing a connected account releases it
  (`GrantRevocation.release/1`); connecting the same one again does not, as
  that would end the access just given.
  """
  @spec save_tested(SendingIdentitySchema.t(), Changeset.t()) :: written()
  def save_tested(settings, changeset) do
    with {:ok, saved} <-
           with_change_notice(
             settings.user_id,
             saved_change(settings, changeset),
             fn -> persist_tested(settings, changeset) end,
             awaiting_activation: not Changeset.get_field(changeset, :enabled)
           ) do
      if account(settings) != account(saved), do: GrantRevocation.release(settings)
      {:ok, saved}
    end
  end

  defp account(settings), do: {settings.method, settings.provider_account_id}

  @doc """
  Switches `settings` on or off, carrying its test evidence along.

  An account is switched on only once its access has been loaded, so a
  `reconnect_required` recorded while it was off is out of date by then. It is
  cleared: it would keep the account out of the keep-alive sweep, and a later
  loss of access from being news to its owner.
  """
  @spec set_enabled(SendingIdentitySchema.t(), boolean()) :: written()
  def set_enabled(settings, enabled) do
    with_change_notice(settings.user_id, lifecycle_change(settings, enabled), fn ->
      settings
      |> Changeset.change([enabled: enabled] ++ outdated_failure(settings, enabled))
      |> update_lifecycle()
    end)
  end

  defp outdated_failure(%{enabled: false, last_error: "reconnect_required"}, true),
    do: [last_error: nil, last_failed_at: nil, failing_notice_owed: false]

  defp outdated_failure(_settings, _enabled), do: []

  @doc "Deletes the owner's identity at exactly `revision`, and releases its account."
  @spec delete(pos_integer(), pos_integer(), pos_integer()) :: :ok | {:error, term()}
  def delete(user_id, id, revision) do
    with {:ok, deleted} <-
           with_change_notice(user_id, "deleted", fn ->
             SendingIdentityQueries.delete(user_id, id, revision)
           end) do
      GrantRevocation.release(deleted)
    end
  end

  defp persist_tested(settings, changeset) do
    revision = if is_nil(settings.id), do: 1, else: settings.revision + 1

    changeset =
      changeset
      |> SendingIdentitySchema.encrypt_credentials()
      |> Changeset.change(
        tested_revision: revision,
        tested_at: Clock.utc_now()
      )
      # A booking send can report failure while this network test is running.
      # Force both clears even when they were nil in the pre-test snapshot.
      |> Changeset.force_change(:last_error, nil)
      |> Changeset.force_change(:last_failed_at, nil)
      |> Changeset.force_change(:failing_notice_owed, false)

    if is_nil(settings.id),
      do: SendingIdentityQueries.insert(changeset),
      else: SendingIdentityQueries.update(changeset)
  end

  # Activation changes invalidate older forms but do not change the tested
  # payload. Carry its test evidence to the new lifecycle revision.
  defp update_lifecycle(changeset) do
    if changeset.data.tested_revision == changeset.data.revision do
      changeset
      |> Changeset.change(tested_revision: changeset.data.revision + 1)
      |> SendingIdentityQueries.update()
    else
      SendingIdentityQueries.update(changeset)
    end
  end

  # Runs `write` and schedules the owner's change notice in one transaction.
  # `nil` is no notice. `opts` go to the scheduler. Returns what `write`
  # returned.
  defp with_change_notice(user_id, change, write, opts \\ [])

  defp with_change_notice(_user_id, nil, write, _opts), do: write.()

  defp with_change_notice(user_id, change, write, opts) do
    Repo.transaction(fn ->
      with {:ok, written} <- write.(),
           :ok <- EmailScheduler.schedule_custom_sender_changed(user_id, change, opts) do
        written
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end
end
