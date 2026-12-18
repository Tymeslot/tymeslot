defmodule Tymeslot.AbuseReports.AbuseReportQueries do
  @moduledoc """
  Persistence for `Tymeslot.AbuseReports.AbuseReportSchema`.
  """

  import Ecto.Query, only: [from: 2]

  alias Tymeslot.AbuseReports.AbuseReportSchema
  alias Tymeslot.Repo

  # Distinguishes the abuse report alert lock from any other advisory locks
  # the application takes. Arbitrary but must stay stable.
  @alert_lock_class 715_005

  @doc "Inserts the report the changeset describes."
  @spec insert(Ecto.Changeset.t()) :: {:ok, AbuseReportSchema.t()} | {:error, Ecto.Changeset.t()}
  def insert(%Ecto.Changeset{} = changeset), do: Repo.insert(changeset)

  @doc """
  Serialises, within the current transaction, every decision to send abuse
  reports to the operator (`pg_advisory_xact_lock/2`, one lock for the
  instance). Released on commit or rollback. Must be called inside a
  transaction.
  """
  @spec lock_alerting() :: :ok
  def lock_alerting do
    Repo.query!("SELECT pg_advisory_xact_lock($1, 0)", [@alert_lock_class])
    :ok
  end

  @doc "When an alert last carried a report, or nil if none ever has."
  @spec last_alerted_at() :: DateTime.t() | nil
  def last_alerted_at,
    do: Repo.one(from(r in AbuseReportSchema, select: max(r.alerted_at)))

  @doc "The oldest `limit` reports no alert has carried yet, oldest first."
  @spec unalerted(pos_integer()) :: [AbuseReportSchema.t()]
  def unalerted(limit) when is_integer(limit) and limit > 0 do
    Repo.all(
      from(r in AbuseReportSchema,
        where: is_nil(r.alerted_at),
        order_by: [asc: r.inserted_at, asc: r.id],
        limit: ^limit
      )
    )
  end

  @doc "How many reports no alert has carried yet."
  @spec count_unalerted() :: non_neg_integer()
  def count_unalerted,
    do: Repo.one(from(r in AbuseReportSchema, where: is_nil(r.alerted_at), select: count(r.id)))

  @doc "Records that an alert sent at `at` carried the reports `ids`."
  @spec mark_alerted([integer()], DateTime.t()) :: :ok
  def mark_alerted(ids, %DateTime{} = at) when is_list(ids) do
    {_count, nil} =
      Repo.update_all(from(r in AbuseReportSchema, where: r.id in ^ids),
        set: [alerted_at: DateTime.truncate(at, :second)]
      )

    :ok
  end

  @doc "How many reports were made against each of `host_user_ids` at or after `since`."
  @spec count_by_host_since([integer()], DateTime.t()) :: %{integer() => non_neg_integer()}
  def count_by_host_since(host_user_ids, %DateTime{} = since) when is_list(host_user_ids) do
    from(r in AbuseReportSchema,
      where: r.host_user_id in ^host_user_ids and r.inserted_at >= ^since,
      group_by: r.host_user_id,
      select: {r.host_user_id, count(r.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "Deletes every report made before `cutoff`."
  @spec delete_before(DateTime.t()) :: {non_neg_integer(), nil}
  def delete_before(%DateTime{} = cutoff),
    do: Repo.delete_all(from(r in AbuseReportSchema, where: r.inserted_at < ^cutoff))
end
