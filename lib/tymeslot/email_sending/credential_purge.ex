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

  A Google account's access is withdrawn at Google before its tokens are
  deleted, so that a leaked token stops working, and a run that dies between
  the two is safe to repeat. That also ends whatever else was connected
  through the same Google account, its owner's calendar and Google Meet
  included, which their notice says. An access Google could not be made to
  withdraw is logged with its owner's id and counted in `revoke_failed`; its
  tokens are deleted all the same.

  Rows are kept: the owner's host and From values stay for setting up again.
  Each batch commits with its owners' notices, worded for what each was using,
  so no owner is purged without being told. Already-purged identities are skipped, so a
  re-run purges and emails only what was saved since.

  `notify: false` sends no emails and withdraws no access, for a trial run on
  a copy of the data, whose tokens are the real ones. `revoke:` decides the
  second on its own.
  A batch that fails raises and rolls back alone; earlier batches stay
  purged, and running it again picks up where it stopped.

  Called through `Tymeslot.EmailSending.purge_all_credentials/1`, which
  passes the revision every purged identity moves to.
  """

  require Logger

  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.EmailSending.GrantRevocation
  alias Tymeslot.EmailSending.SendingIdentityQueries
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Repo

  # The batch size the moduledoc names.
  @purge_batch_size 500
  # One batch's update and notice inserts take well under a second; the bound
  # only stops a lock wait from hanging the incident command.
  @purge_batch_timeout_ms 60_000
  @revoke_concurrency 10
  # Past the revoke request's own timeout, so that only a stuck one is killed.
  @revoke_timeout_ms 30_000

  @type counts :: %{
          purged: non_neg_integer(),
          notified: non_neg_integer(),
          revoked: non_neg_integer(),
          revoke_failed: non_neg_integer()
        }

  @doc "Purges every identity in batches, moving each to `revision_ceiling`."
  @spec run(keyword(), pos_integer()) ::
          {:ok, counts()}
  def run(opts, revision_ceiling) do
    notify? = Keyword.get(opts, :notify, true)

    run = %{
      notify?: notify?,
      revoke?: Keyword.get(opts, :revoke, notify?),
      revision_ceiling: revision_ceiling
    }

    counts = purge_from(0, run, %{purged: 0, notified: 0, revoked: 0, revoke_failed: 0})
    Logger.info("Custom sender credentials purged", Map.to_list(counts))

    {:ok, counts}
  end

  defp purge_from(after_id, run, counts) do
    counts = if run.revoke?, do: revoke_batch(after_id, counts), else: counts

    {:ok, purged} =
      Repo.transaction(fn -> purge_batch(after_id, run) end, timeout: @purge_batch_timeout_ms)

    case List.last(purged) do
      nil ->
        counts

      {last_id, _user_id, _method} ->
        notified = if run.notify?, do: length(purged), else: 0

        purge_from(last_id, run, %{
          counts
          | purged: counts.purged + length(purged),
            notified: counts.notified + notified
        })
    end
  end

  # Outside the purge's transaction, which would otherwise hold its row locks
  # for as long as Google takes to answer.
  defp revoke_batch(after_id, counts) do
    accounts =
      SendingIdentityQueries.list_purgeable_accounts(:google, after_id, @purge_batch_size)

    accounts
    |> Tasks.async_stream(&revoke/1,
      max_concurrency: @revoke_concurrency,
      timeout: @revoke_timeout_ms,
      on_timeout: :kill_task
    )
    |> Enum.zip(accounts)
    |> Enum.reduce(counts, fn
      {{:ok, :ok}, _identity}, counts ->
        %{counts | revoked: counts.revoked + 1}

      {_failure, identity}, counts ->
        Logger.error("Google access of a purged custom sender not withdrawn",
          user_id: identity.user_id
        )

        %{counts | revoke_failed: counts.revoke_failed + 1}
    end)
  end

  # The purge goes on whatever happens to one account.
  defp revoke(identity) do
    GrantRevocation.revoke(identity)
  rescue
    error ->
      Logger.error("Withdrawing a purged custom sender's Google access failed unexpectedly",
        exception: LogFormat.reason(error.__struct__)
      )

      {:error, :unexpected_failure}
  end

  defp purge_batch(after_id, %{notify?: notify?, revision_ceiling: revision_ceiling}) do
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
  defp notice({_id, user_id, :google}), do: {user_id, "purged_google"}
  defp notice({_id, user_id, :microsoft}), do: {user_id, "purged_microsoft"}
end
