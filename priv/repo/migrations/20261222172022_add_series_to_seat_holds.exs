defmodule Tymeslot.Repo.Migrations.AddSeriesToSeatHolds do
  @moduledoc """
  Adds `series_id` and `series_position` to `seat_holds`, so the holds that
  reserve one booker's seats on every date of a paid package know the series
  they belong to and which date each one is for.

  Both columns are nullable and nothing is backfilled: every existing hold is
  for a single session. A nilified `series_id` (the series row gone with its
  host) leaves the position behind; read `series_position` only together with
  `series_id`. The unique index allows one hold per date of a series.
  """

  use Ecto.Migration

  # excellent_migrations:safety-assured-for-this-file column_reference_added
  # excellent_migrations:safety-assured-for-this-file column_removed
  # excellent_migrations:safety-assured-for-this-file index_not_concurrently
  # excellent_migrations:safety-assured-for-this-file raw_sql_executed
  #
  # The reference column is new and empty, so its foreign key validates no
  # row and both partial indexes are built over none. `seat_holds` is small,
  # as settled holds are pruned, so a plain (non-concurrent) build is
  # acceptable and keeps the migration in one transaction. The rollback drops
  # only the columns added here.

  def up do
    alter table(:seat_holds) do
      add_if_not_exists(
        :series_id,
        references(:booking_series, type: :binary_id, on_delete: :nilify_all)
      )

      add_if_not_exists(:series_position, :integer)
    end

    # Data preparation for the unique index: the column was added empty a
    # moment ago in this same transaction, so this matches no row. It states
    # that no existing hold can violate the index.
    execute("UPDATE seat_holds SET series_id = NULL WHERE series_id IS NOT NULL")

    create(
      index(:seat_holds, [:series_id],
        name: :seat_holds_series_id_index,
        where: "series_id IS NOT NULL"
      )
    )

    create(
      unique_index(:seat_holds, [:series_id, :series_position],
        name: :seat_holds_series_position_index,
        where: "series_id IS NOT NULL"
      )
    )
  end

  def down do
    drop_if_exists(
      index(:seat_holds, [:series_id, :series_position], name: :seat_holds_series_position_index)
    )

    drop_if_exists(index(:seat_holds, [:series_id], name: :seat_holds_series_id_index))

    alter table(:seat_holds) do
      remove_if_exists(:series_position, :integer)
      remove_if_exists(:series_id, references(:booking_series, type: :binary_id))
    end
  end
end
