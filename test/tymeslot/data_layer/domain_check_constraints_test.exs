defmodule Tymeslot.DataLayer.DomainCheckConstraintsTest do
  @moduledoc """
  The schemas assume domain invariants (a meeting ends after it starts) that DB
  check constraints enforce. These tests insert structs directly (bypassing the
  changesets) to prove the DB rejects violating rows.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :database

  import Tymeslot.Factory

  describe "meetings_end_after_start" do
    test "rejects a meeting whose end_time is not after its start_time" do
      start = DateTime.utc_now(:second)

      assert_raise Ecto.ConstraintError, ~r/meetings_end_after_start/, fn ->
        insert(:meeting, start_time: DateTime.add(start, 3600, :second), end_time: start)
      end
    end
  end
end
