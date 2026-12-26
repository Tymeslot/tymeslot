defmodule Tymeslot.Integrations.Calendar.BookabilityOverrideQueries do
  @moduledoc """
  Data access for `event_bookability_overrides`.
  """

  import Ecto.Query

  alias Tymeslot.Integrations.Calendar.BookabilityOverrideSchema
  alias Tymeslot.Integrations.Calendar.ICalNormaliser.Expansion
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Repo

  # Kept well under PostgreSQL's 65,535 bind-parameter limit.
  @chunk_size 1000

  @doc "Stores the choice for one event, replacing any earlier one."
  @spec upsert(integer(), integer(), String.t(), boolean()) ::
          {:ok, BookabilityOverrideSchema.t()} | {:error, Ecto.Changeset.t()}
  def upsert(user_id, integration_id, uid, busy?) do
    %BookabilityOverrideSchema{}
    |> BookabilityOverrideSchema.changeset(%{
      user_id: user_id,
      calendar_integration_id: integration_id,
      provider_uid: uid,
      busy: busy?
    })
    |> Repo.insert(
      on_conflict: {:replace, [:busy, :updated_at]},
      conflict_target: [:user_id, :calendar_integration_id, :provider_uid],
      returning: true
    )
  end

  @doc "Removes the choice for one event, if there is one."
  @spec delete(integer(), integer(), String.t()) :: :ok
  def delete(user_id, integration_id, uid) do
    BookabilityOverrideSchema
    |> where(
      [o],
      o.user_id == ^user_id and o.calendar_integration_id == ^integration_id and
        o.provider_uid == ^uid
    )
    |> Repo.delete_all()

    :ok
  end

  @doc """
  Stores the choice for every date of the CalDAV series `series_uid`, under
  that UID, in place of those made on single dates of it.
  """
  @spec upsert_series(integer(), integer(), String.t(), boolean()) ::
          {:ok, BookabilityOverrideSchema.t()} | {:error, Ecto.Changeset.t()}
  def upsert_series(user_id, integration_id, series_uid, busy?) do
    Repo.transaction(fn ->
      delete_dates(user_id, integration_id, series_uid)

      case upsert(user_id, integration_id, series_uid, busy?) do
        {:ok, override} -> override
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  @doc "Removes the choice for the series `series_uid` and those for single dates of it."
  @spec delete_series(integer(), integer(), String.t()) :: :ok
  def delete_series(user_id, integration_id, series_uid) do
    delete_dates(user_id, integration_id, series_uid)
    delete(user_id, integration_id, series_uid)
  end

  defp delete_dates(user_id, integration_id, series_uid) do
    of_dates =
      BookabilityOverrideSchema
      |> where([o], o.user_id == ^user_id and o.calendar_integration_id == ^integration_id)
      |> where([o], fragment("starts_with(?, ?)", o.provider_uid, ^"#{series_uid}_"))
      |> select([o], {o.id, o.provider_uid})
      |> Repo.all()
      |> Enum.filter(fn {_id, uid} -> Expansion.series_uid(uid) == series_uid end)
      |> Enum.map(&elem(&1, 0))

    Repo.delete_all(where(BookabilityOverrideSchema, [o], o.id in ^of_dates))
  end

  @doc """
  Deletes the choices made on the events `uids` of the integration
  `integration_id` that no cached row of the integration carries any more,
  and returns how many went.

  Called with the uids of cached rows just removed because their event is
  gone: deleted from the calendar, dropped from a feed, or deleted here.
  Never call it for rows that are merely absent (a failed or partial read,
  a calendar the organiser deselected), since the organiser still expects
  those choices. Matched on the uid alone, never on a date: a row put straight
  back (a full refresh deletes and reinserts) keeps its choice.

  The choice for a whole CalDAV series is under the UID its dates share, and
  goes with the last of them. One made on an event of its own goes once that
  event is given a repeat rule, as it was never made for the dates the rule
  adds, but stays with an event that now lists its dates
  (`ListedDateChoiceQueries`).
  """
  @spec delete_orphaned(integer(), [String.t()]) :: non_neg_integer()
  def delete_orphaned(_integration_id, []), do: 0

  def delete_orphaned(integration_id, uids) do
    series_uids = for uid <- uids, series_uid = Expansion.series_uid(uid), do: series_uid

    delete_unless(integration_id, uids, on_listed_dates()) +
      delete_unless(integration_id, series_uids -- uids, dynamic([e], true))
  end

  @spec delete_unless(integer(), [String.t()], Ecto.Query.dynamic_expr()) :: non_neg_integer()
  defp delete_unless(integration_id, uids, in_series) do
    uids
    |> Enum.uniq()
    |> Enum.chunk_every(@chunk_size)
    |> Enum.reduce(0, fn chunk, total ->
      {count, _rows} =
        Repo.delete_all(
          from(o in BookabilityOverrideSchema,
            as: :override,
            where: o.calendar_integration_id == ^integration_id and o.provider_uid in ^chunk,
            where: not exists(cached_event(in_series))
          )
        )

      total + count
    end)
  end

  # A row of the event the choice is on: its own, or one of a series under its
  # UID that meets `in_series`.
  defp cached_event(in_series) do
    of_series =
      dynamic(
        [e],
        fragment("?->>'uid'", e.provider_metadata) == parent_as(:override).provider_uid and
          ^in_series
      )

    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == parent_as(:override).calendar_integration_id)
    |> where(^dynamic([e], e.uid == parent_as(:override).provider_uid or ^of_series))
    |> select([e], 1)
  end

  defp on_listed_dates do
    dynamic(
      [e],
      is_nil(e.recurrence_rule) and
        fragment("coalesce(?->'rdates', '[]') not in ('[]', 'null')", e.provider_metadata)
    )
  end

  @doc "Every choice the user has made."
  @spec list_for_user(integer()) :: [BookabilityOverrideSchema.t()]
  def list_for_user(user_id) do
    BookabilityOverrideSchema
    |> where([o], o.user_id == ^user_id)
    |> Repo.all()
  end
end
