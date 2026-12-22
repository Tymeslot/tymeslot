defmodule Tymeslot.Migrations.RaiseMinimumNoticeLimitTo90DaysTest do
  @moduledoc """
  Verifies `20261222122804_raise_minimum_notice_limit_to_90_days`: a meeting
  type's notice may reach 2160 hours and no further, existing values are kept,
  and rolling back shortens a notice the old limit does not allow.
  """
  use Tymeslot.DataCase, async: false

  @moduletag :meeting_types
  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  import Tymeslot.Factory

  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_222_122_804

  test "rolling back shortens a longer notice, and migrating again allows it" do
    long = insert(:meeting_type, min_advance_hours: 2160)
    short = insert(:meeting_type, min_advance_hours: 24)
    inherited = insert(:meeting_type, min_advance_hours: nil)

    MigrationRunner.down!(@version)

    assert Enum.map([long, short, inherited], &Repo.reload!(&1).min_advance_hours) ==
             [168, 24, nil]

    MigrationRunner.up!(@version)

    assert Enum.map([long, short, inherited], &Repo.reload!(&1).min_advance_hours) ==
             [168, 24, nil]

    Repo.query!("UPDATE meeting_types SET min_advance_hours = 2160 WHERE id = $1", [long.id])

    assert_raise Postgrex.Error, ~r/meeting_types_min_advance_hours_range/, fn ->
      Repo.query!("UPDATE meeting_types SET min_advance_hours = 2161 WHERE id = $1", [long.id])
    end
  end
end
