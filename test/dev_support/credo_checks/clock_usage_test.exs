Code.require_file(
  "dev_support/credo_checks/clock_usage.ex",
  Path.join(__DIR__, "../../..")
)

defmodule CredoChecks.ClockUsageTest do
  use Credo.Test.Case, async: false

  alias CredoChecks.ClockUsage

  @moduletag :dev_support

  @paths ["/tymeslot/bookings/"]

  @reads_wall_clock """
  defmodule Example do
    def now, do: DateTime.utc_now()
  end
  """

  @reads_clock """
  defmodule Example do
    def now, do: Tymeslot.Clock.utc_now()
  end
  """

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  test "flags a wall-clock read in a managed lib path" do
    @reads_wall_clock
    |> to_source_file("lib/tymeslot/bookings/example.ex")
    |> run_check(ClockUsage, paths: @paths)
    |> assert_issue()
  end

  test "accepts a read through Tymeslot.Clock in a managed lib path" do
    @reads_clock
    |> to_source_file("lib/tymeslot/bookings/example.ex")
    |> run_check(ClockUsage, paths: @paths)
    |> refute_issues()
  end

  test "ignores a test whose path only mirrors a managed lib path" do
    @reads_wall_clock
    |> to_source_file("test/tymeslot/bookings/example_test.exs")
    |> run_check(ClockUsage, paths: @paths)
    |> refute_issues()
  end

  test "ignores a path no entry names" do
    @reads_wall_clock
    |> to_source_file("lib/tymeslot/meetings/example.ex")
    |> run_check(ClockUsage, paths: @paths)
    |> refute_issues()
  end
end
