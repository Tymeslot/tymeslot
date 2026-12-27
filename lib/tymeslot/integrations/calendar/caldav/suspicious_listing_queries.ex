defmodule Tymeslot.Integrations.Calendar.CalDAV.SuspiciousListingQueries do
  @moduledoc """
  Reads and writes the `suspicious_listings` column of `calendar_integrations`:
  the calendars whose last listing the deletion circuit breaker refused
  (`CalDAV.SyncReconciler`), by path, each with the time of the first refusal
  since it was last read well.

  Each write is one atomic jsonb edit rather than a changeset over the whole
  map, since a sync writes one calendar after another from the integration it
  loaded at the start.
  """

  import Ecto.Query

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Repo

  @doc """
  Since when the listings of the calendar at `path` have been refused, or nil
  when the last one was not.
  """
  @spec refused_since(pos_integer(), String.t()) :: DateTime.t() | nil
  def refused_since(id, path) do
    query =
      from(ci in CalendarIntegrationSchema,
        where: ci.id == ^id,
        select: fragment("? ->> ?::text", ci.suspicious_listings, ^path)
      )

    with since when is_binary(since) <- Repo.one(query) do
      {:ok, since, 0} = DateTime.from_iso8601(since)
      since
    end
  end

  @doc "Records a refusal at `now`, unless an earlier one is on record."
  @spec put_new(pos_integer(), String.t(), DateTime.t()) :: :ok
  def put_new(id, path, now) do
    query =
      from(ci in CalendarIntegrationSchema,
        where: ci.id == ^id,
        update: [
          set: [
            suspicious_listings:
              fragment(
                "jsonb_build_object(?::text, ?::text) || COALESCE(?, '{}'::jsonb)",
                ^path,
                ^DateTime.to_iso8601(now),
                ci.suspicious_listings
              )
          ]
        ]
      )

    Repo.update_all(query, [])
    :ok
  end

  @doc "Forgets the refusals of the calendar at `path`, which was read well."
  @spec delete(pos_integer(), String.t()) :: :ok
  def delete(id, path) do
    query =
      from(ci in CalendarIntegrationSchema,
        where: ci.id == ^id and fragment("jsonb_exists(?, ?)", ci.suspicious_listings, ^path),
        update: [
          set: [suspicious_listings: fragment("? - ?::text", ci.suspicious_listings, ^path)]
        ]
      )

    Repo.update_all(query, [])
    :ok
  end
end
