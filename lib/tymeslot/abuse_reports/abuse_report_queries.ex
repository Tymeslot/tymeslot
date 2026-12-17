defmodule Tymeslot.AbuseReports.AbuseReportQueries do
  @moduledoc """
  Persistence for `Tymeslot.AbuseReports.AbuseReportSchema`.
  """

  import Ecto.Query, only: [from: 2]

  alias Tymeslot.AbuseReports.AbuseReportSchema
  alias Tymeslot.Repo

  @doc "Inserts the report the changeset describes."
  @spec insert(Ecto.Changeset.t()) :: {:ok, AbuseReportSchema.t()} | {:error, Ecto.Changeset.t()}
  def insert(%Ecto.Changeset{} = changeset), do: Repo.insert(changeset)

  @doc "How many reports were made against `profile_id` at or after `since`."
  @spec count_for_profile_since(integer(), DateTime.t()) :: non_neg_integer()
  def count_for_profile_since(profile_id, %DateTime{} = since) do
    Repo.aggregate(
      from(r in AbuseReportSchema,
        where: r.profile_id == ^profile_id and r.inserted_at >= ^since
      ),
      :count
    )
  end

  @doc "Deletes every report made before `cutoff`."
  @spec delete_before(DateTime.t()) :: {non_neg_integer(), nil}
  def delete_before(%DateTime{} = cutoff),
    do: Repo.delete_all(from(r in AbuseReportSchema, where: r.inserted_at < ^cutoff))
end
