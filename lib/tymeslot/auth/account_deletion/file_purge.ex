defmodule Tymeslot.Auth.AccountDeletion.FilePurge do
  @moduledoc """
  Removes a deleted profile's uploaded avatars and theme backgrounds from
  disk.

  The database cascade deletes only rows, and an avatar is usually a photo of
  the person, so a file left behind is personal data kept past an erasure
  request with nothing pointing at it. The first attempt is made inline once
  the deletion has committed; a file that cannot be removed then is retried
  in the background (`Tymeslot.Workers.AccountFilesPurgeWorker`), and the
  operator is alerted with the paths to remove by hand once no further
  attempt will be made.
  """

  require Logger

  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Profiles
  alias Tymeslot.ThemeCustomizations
  alias Tymeslot.Workers.AccountFilesPurgeWorker

  @type failure :: %{files: :avatars | :theme_backgrounds, reason: term(), path: Path.t()}

  @doc """
  Removes the profile's upload directories. Returns the directories that could
  not be removed, with why.
  """
  @spec purge(pos_integer()) :: :ok | {:error, [failure()]}
  def purge(profile_id) do
    failures =
      for {files, outcome} <- [
            avatars: Profiles.delete_avatar_files(profile_id),
            theme_backgrounds: ThemeCustomizations.delete_profile_files(profile_id)
          ],
          outcome != :ok do
        {:error, reason, path} = outcome
        %{files: files, reason: reason, path: path}
      end

    if failures == [], do: :ok, else: {:error, failures}
  end

  @doc """
  The inline attempt for a profile whose account `user_id` has just been
  deleted. What cannot be removed now is queued for another attempt, or, when
  even that fails, reported to the operator at once. The deletion itself has
  already happened and is never undone, so this always returns `:ok`.
  """
  @spec purge_after_deletion(pos_integer(), pos_integer()) :: :ok
  def purge_after_deletion(profile_id, user_id) do
    with {:error, failures} <- purge(profile_id) do
      Logger.warning("Account deleted but its uploaded files could not be removed yet; retrying",
        user_id: user_id,
        profile_id: profile_id,
        files: Enum.map(failures, & &1.files),
        reason: LogFormat.reason(hd(failures).reason)
      )

      with {:error, _reason} <- AccountFilesPurgeWorker.enqueue(profile_id) do
        report(profile_id, failures)
      end
    end

    :ok
  end

  @doc """
  Tells the operator that a deleted profile's files are still on disk and
  where, for when no further attempt will be made.
  """
  @spec report(pos_integer(), [failure()]) :: :ok | {:error, term()}
  def report(profile_id, failures) do
    Logger.error("Uploaded files of a deleted account could not be removed",
      profile_id: profile_id,
      paths: Enum.map(failures, & &1.path),
      reason: LogFormat.reason(hd(failures).reason)
    )

    AdminAlerts.report(:account_files_delete_failed,
      summary: "A deleted account's uploaded files are still on disk; remove them by hand",
      reason: hd(failures).reason,
      context: %{profile_id: profile_id, paths: Enum.map_join(failures, ", ", & &1.path)}
    )
  end
end
