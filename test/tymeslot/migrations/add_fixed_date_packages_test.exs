defmodule Tymeslot.Migrations.AddFixedDatePackagesTest do
  @moduledoc """
  Rolls the fixed-date package migrations down and back up: rows that predate
  them survive, and a rollback leaves only rows the narrow checks accept. A
  package type becomes a type without a series, switched off when it takes
  payment, and a booked package a series of sessions at its share of the price.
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

  @checks ~w(meeting_types_series_check booking_series_mode_check booking_series_rule_check)

  defp package_type(attrs),
    do:
      insert(
        :meeting_type,
        [series_mode: :package, fixed_dates: true, max_participants: 5] ++ attrs
      )

  defp booked_package(attrs),
    do: insert(:booking_series, [mode: :package, frequency: nil, interval: nil] ++ attrs)

  defp active?(type) do
    [[active?]] =
      Repo.query!("SELECT is_active FROM meeting_types WHERE id = $1", [type.id]).rows

    active?
  end

  defp price(series) do
    [[cents]] =
      Repo.query!("SELECT unit_price_cents FROM booking_series WHERE id = $1", [
        UUID.dump!(series.id)
      ]).rows

    cents
  end

  # Whether each check holds for every row, not only for those written since.
  defp validated do
    %{rows: rows} =
      Repo.query!(
        "SELECT conname, convalidated FROM pg_constraint WHERE conname = ANY($1)",
        [@checks]
      )

    Map.new(rows, &List.to_tuple/1)
  end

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

  test "a rollback makes a booked package a series priced by the session" do
    paid = booked_package(occurrences_count: 4, unit_price_cents: 10_001)
    free = booked_package(occurrences_count: 3, unit_price_cents: nil)

    per_session =
      insert(:booking_series,
        mode: :flexible,
        frequency: nil,
        interval: nil,
        occurrences_count: 4,
        unit_price_cents: 10_001
      )

    MigrationRunner.down!(@modes)

    assert Enum.map([paid, free, per_session], &{series_mode(&1), price(&1)}) ==
             [{"flexible", 2_500}, {"flexible", nil}, {"flexible", 10_001}]

    assert validated() == Map.new(@checks, &{&1, true})
  end

  test "a rollback switches off a paid package, whose price is not one date's" do
    paid = package_type(payment_required: true, price_cents: 10_000)
    free = package_type([])
    paid_single = insert(:meeting_type, payment_required: true, price_cents: 10_000)

    MigrationRunner.down!(@modes)

    assert Enum.map([paid, free, paid_single], &{type_mode(&1), active?(&1)}) ==
             [{nil, false}, {nil, true}, {nil, true}]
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
