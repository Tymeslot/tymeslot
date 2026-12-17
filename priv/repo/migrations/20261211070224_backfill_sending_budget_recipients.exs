defmodule Tymeslot.Repo.Migrations.BackfillSendingBudgetRecipients do
  @moduledoc """
  Records the guests of every calendar event already cached as invited to
  it by the account that owns its calendar (`sending_budget_recipients`, see
  `Tymeslot.AccountLimits.SendingBudget`), as if each had been charged.

  Without it the table starts empty, and every notice asked for before it
  existed would be dropped when it goes out: the debounced update and the
  invitations and cancellations waiting for an edit saved to sync later
  reach only the addresses recorded for their event, and nothing charges
  them where they are sent. Notices asked for from then on charge whoever
  is not recorded, as they are asked for.

  Two sources, each read in batches and written with `ON CONFLICT DO
  NOTHING`, so a run interrupted part way can simply be run again:

    * every cached event's attendees, for the owner of its calendar;
    * the attendees as they were before the change of each membership job
      still waiting for its edit to reach the calendar
      (`Tymeslot.Meetings.AttendeeNotifications.MembershipWorker`), whose
      removed guests are on the event no longer.

  The cache holds at most the sync window's events (a year back and a year
  ahead), so the table gets at most one row per attendee entry already
  stored there.

  Addresses are hashed here, in Elixir, rather than in SQL, because
  PostgreSQL's `lower/1` and `btrim/1` do not fold case and whitespace as
  Elixir does, and the rows must match the hashes `SendingBudget` computes:
  the address trimmed and lower-cased as `String.trim/1` and
  `String.downcase/1` do, and the event by its uid. The worker is named as a
  string so this file keeps compiling if the module is ever renamed.

  `down/0` removes nothing: the rows it wrote cannot be told from those
  charged since, and the table goes with the previous migration's rollback.
  """

  use Ecto.Migration

  # The backfill is raw SQL by nature, and runs outside a transaction so
  # that each batch commits on its own and no lock is held across the whole
  # cache. The table it writes to is new and read by nothing yet.
  # excellent_migrations:safety-assured-for-this-file raw_sql_executed

  @disable_ddl_transaction true
  @disable_migration_lock true

  @batch 500
  @membership_worker "Tymeslot.Meetings.AttendeeNotifications.MembershipWorker"

  def up do
    backfill_events(0)
    backfill_membership_jobs(0)
  end

  def down, do: :ok

  defp backfill_events(after_id) do
    %{rows: rows} =
      repo().query!(
        """
        SELECT e.id, i.user_id, e.uid, e.attendees
        FROM provider_calendar_events e
        JOIN calendar_integrations i ON i.id = e.calendar_integration_id
        WHERE e.id > $1 AND cardinality(e.attendees) > 0
        ORDER BY e.id
        LIMIT $2
        """,
        [after_id, @batch]
      )

    rows
    |> Enum.flat_map(fn [_id, user_id, uid, attendees] -> entries(user_id, uid, attendees) end)
    |> insert()

    case List.last(rows) do
      [last_id | _rest] -> backfill_events(last_id)
      nil -> :ok
    end
  end

  defp backfill_membership_jobs(after_id) do
    %{rows: rows} =
      repo().query!(
        """
        SELECT id, args
        FROM oban_jobs
        WHERE id > $1 AND worker = $2
          AND state IN ('available', 'scheduled', 'executing', 'retryable')
        ORDER BY id
        LIMIT $3
        """,
        [after_id, @membership_worker, @batch]
      )

    rows
    |> Enum.flat_map(fn [_id, args] -> job_entries(args) end)
    |> insert()

    case List.last(rows) do
      [last_id | _rest] -> backfill_membership_jobs(last_id)
      nil -> :ok
    end
  end

  defp job_entries(%{"owner_user_id" => user_id, "uid" => uid, "attendees_before" => attendees})
       when is_integer(user_id),
       do: entries(user_id, uid, attendees)

  defp job_entries(_malformed), do: []

  defp entries(user_id, uid, attendees)
       when is_integer(user_id) and is_binary(uid) and uid != "" and is_list(attendees) do
    event_hash = :crypto.hash(:sha256, uid)

    attendees
    |> Enum.map(&email/1)
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.map(&{user_id, event_hash, :crypto.hash(:sha256, &1)})
  end

  defp entries(_user_id, _uid, _attendees), do: []

  defp email(%{"email" => email}), do: email
  defp email(_not_an_attendee), do: nil

  defp insert([]), do: :ok

  # A job's owner may have been deleted since it was queued; the rows of a
  # user who no longer exists are skipped rather than refused by the
  # foreign key.
  defp insert(entries) do
    {user_ids, event_hashes, address_hashes} =
      Enum.reduce(entries, {[], [], []}, fn {user_id, event_hash, address_hash}, {u, e, a} ->
        {[user_id | u], [event_hash | e], [address_hash | a]}
      end)

    repo().query!(
      """
      INSERT INTO sending_budget_recipients (user_id, event_hash, address_hash, inserted_at)
      SELECT t.user_id, t.event_hash, t.address_hash, now() AT TIME ZONE 'UTC'
      FROM unnest($1::bigint[], $2::bytea[], $3::bytea[]) AS t(user_id, event_hash, address_hash)
      WHERE EXISTS (SELECT 1 FROM users WHERE users.id = t.user_id)
      ON CONFLICT (user_id, event_hash, address_hash) DO NOTHING
      """,
      [user_ids, event_hashes, address_hashes]
    )

    :ok
  end
end
