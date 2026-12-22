defmodule Tymeslot.EmailSending.CredentialPurge do
  @moduledoc """
  Removes every stored custom sender credential, for an operator responding
  to a suspected leak. A release runs it on the live node through
  `Tymeslot.Release.purge_custom_sender_credentials/1`, which also prints
  the counts.

  In batches of 500, each identity still holding a credential
  (or enabled) is disabled, loses its credentials or tokens and its test evidence, and
  moves to a new revision, so every send that has not yet loaded credentials
  fails closed in `Tymeslot.EmailSending.delivery_credentials/1`. A send that
  loaded them before the purge still holds them in memory and can
  authenticate with them until its send deadline; rotate the credentials on
  the mail server itself to cut that off. Deleting a Microsoft account's
  tokens does not withdraw them at Microsoft either; only the owner can.
  Rows are kept: the owner's host and From values stay for setting up again.
  Each batch commits with its owners' notices, worded for what each was using,
  so no owner is purged without being told. Already-purged identities are skipped, so a
  re-run purges and emails only what was saved since.

  `notify: false` sends no emails, for a trial run on a copy of the data.
  A batch that fails raises and rolls back alone; earlier batches stay
  purged, and running it again picks up where it stopped.

  Called through `Tymeslot.EmailSending.purge_all_credentials/1`, which
  passes the revision every purged identity moves to.
  """

  require Logger

  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.EmailSending.SendingIdentityQueries
  alias Tymeslot.Repo

  # The batch size the moduledoc names.
  @purge_batch_size 500
  # One batch's update and notice inserts take well under a second; the bound
  # only stops a lock wait from hanging the incident command.
  @purge_batch_timeout_ms 60_000

  @doc "Purges every identity in batches, moving each to `revision_ceiling`."
  @spec run(keyword(), pos_integer()) ::
          {:ok, %{purged: non_neg_integer(), notified: non_neg_integer()}}
  def run(opts, revision_ceiling) do
    notify? = Keyword.get(opts, :notify, true)
    counts = purge_from(0, notify?, revision_ceiling, %{purged: 0, notified: 0})

    Logger.info("Custom sender credentials purged",
      purged: counts.purged,
      notified: counts.notified
    )

    {:ok, counts}
  end

  defp purge_from(after_id, notify?, revision_ceiling, counts) do
    {:ok, purged} =
      Repo.transaction(fn -> purge_batch(after_id, notify?, revision_ceiling) end,
        timeout: @purge_batch_timeout_ms
      )

    case List.last(purged) do
      nil ->
        counts

      {last_id, _user_id, _method} ->
        notified = if notify?, do: length(purged), else: 0

        purge_from(last_id, notify?, revision_ceiling, %{
          purged: counts.purged + length(purged),
          notified: counts.notified + notified
        })
    end
  end

  defp purge_batch(after_id, notify?, revision_ceiling) do
    purged =
      SendingIdentityQueries.purge_credentials_batch(
        after_id,
        @purge_batch_size,
        revision_ceiling
      )

    if notify? and purged != [],
      do: EmailScheduler.schedule_custom_sender_purged(Enum.map(purged, &notice/1))

    purged
  end

  defp notice({_id, user_id, :smtp}), do: {user_id, "purged"}
  defp notice({_id, user_id, :microsoft}), do: {user_id, "purged_microsoft"}
end
