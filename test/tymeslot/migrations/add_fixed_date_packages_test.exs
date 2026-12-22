defmodule Tymeslot.Migrations.AddFixedDatePackagesTest do
  @moduledoc """
  Rolls the fixed-date package migrations down and back up: rows that predate
  them survive, a rollback turns package types into types without a series and
  deletes no booked package, and going up again accepts what was kept.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :bookings
  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  alias Ecto.UUID
  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @modes 20_261_222_172_020
  @seat_holds 20_261_222_172_022

  defp type_mode(type) do
    [[mode]] =
      Repo.query!("SELECT series_mode FROM meeting_types WHERE id = $1", [type.id]).rows

    mode
  end

  defp series_mode(series) do
    [[mode]] =
      Repo.query!("SELECT mode FROM booking_series WHERE id = $1", [UUID.dump!(series.id)]).rows

    mode
  end

  test "existing series types and series survive a down and up" do
    type =
      insert(:meeting_type,
        series_mode: :flexible,
        series_min_occurrences: 2,
        series_max_occurrences: 6
      )

    plain = insert(:meeting_type)
    series = insert(:booking_series)

    MigrationRunner.rerun!(@modes)

    assert type_mode(type) == "flexible"
    assert type_mode(plain) == nil
    assert series_mode(series) == "recurring"
  end

  test "a rollback leaves a package type without a series and keeps a booked package" do
    type =
      insert(:meeting_type, series_mode: :package, fixed_dates: true, max_participants: 5)

    series = insert(:booking_series, mode: :package, frequency: nil, interval: nil)

    MigrationRunner.down!(@modes)

    assert type_mode(type) == nil
    assert series_mode(series) == "package"

    MigrationRunner.up!(@modes)

    assert series_mode(series) == "package"
  end

  test "a rollback refuses a new package again" do
    type = insert(:meeting_type)
    series = insert(:booking_series)

    MigrationRunner.down!(@modes)

    refused = fn sql, id ->
      assert {:error, %Postgrex.Error{postgres: %{constraint: constraint}}} =
               Repo.query(sql, [id], mode: :savepoint)

      constraint
    end

    assert refused.("UPDATE meeting_types SET series_mode = 'package' WHERE id = $1", type.id) ==
             "meeting_types_series_check"

    assert refused.(
             "UPDATE booking_series SET mode = 'package' WHERE id = $1",
             UUID.dump!(series.id)
           ) == "booking_series_mode_check"
  end

  test "a hold survives a down and up, belonging to no series" do
    hold = insert(:seat_hold)

    MigrationRunner.rerun!(@seat_holds)

    assert [[nil, nil]] =
             Repo.query!("SELECT series_id, series_position FROM seat_holds WHERE id = $1", [
               UUID.dump!(hold.id)
             ]).rows
  end
end
