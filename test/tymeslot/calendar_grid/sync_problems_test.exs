defmodule Tymeslot.CalendarGrid.SyncProblemsTest do
  @moduledoc "Which accounts the calendar's sync banner names, and why."

  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :unit

  alias Tymeslot.CalendarGrid.SyncProblems

  @work %{id: 1, name: "Work account", needs_reauth: false}
  @home %{id: 2, name: "Home", needs_reauth: false}

  defp pending(integration_id, summary),
    do: %{
      id: 9,
      calendar_integration_id: integration_id,
      summary: summary,
      sync_state: "locally_modified"
    }

  test "an account whose sync keeps failing is unreachable, with the changes waiting on it" do
    events = [
      pending(1, "Dentist"),
      %{id: 8, calendar_integration_id: 1, summary: "Lunch", sync_state: "synced"}
    ]

    assert SyncProblems.list([@work, @home], events, MapSet.new([1])) == [
             %{
               integration_id: 1,
               account: "Work account",
               kind: :unreachable,
               pending: ["Dentist"]
             }
           ]
  end

  test "an account the system paused says so, even one to sign in to again" do
    paused = Map.put(@work, :paused_by_system_at, ~U[2026-12-23 02:00:00Z])

    for account <- [paused, %{paused | needs_reauth: true}] do
      assert [%{integration_id: 1, kind: :paused}] =
               SyncProblems.list([account, @home], [], MapSet.new([1]))
    end
  end

  test "changes waiting on an account that has not failed are named as waiting" do
    assert [%{integration_id: 2, kind: :waiting, pending: ["Gym"]}] =
             SyncProblems.list([@work, @home], [pending(2, "Gym")], MapSet.new())
  end

  test "an account that needs signing in again says so first" do
    assert [%{kind: :reauth}] =
             SyncProblems.list([%{@work | needs_reauth: true}], [], MapSet.new([1]))
  end

  test "an account that only refuses bookings goes on syncing, so it is named only if that fails" do
    refusing =
      Map.merge(@work, %{
        needs_reauth: true,
        reauth_cause: :write_unauthorized,
        writes_refused_at: ~U[2026-12-23 02:00:00Z]
      })

    assert SyncProblems.list([refusing], [], MapSet.new()) == []
    assert [%{kind: :unreachable}] = SyncProblems.list([refusing], [], MapSet.new([1]))

    assert [%{kind: :reauth}] =
             SyncProblems.list(
               [%{refusing | reauth_cause: :rejected_credentials}],
               [],
               MapSet.new()
             )
  end

  test "nothing to say when every account is fine" do
    assert SyncProblems.list(
             [@work, @home],
             [%{id: 3, kind: :booking, summary: "Call"}],
             MapSet.new()
           ) == []
  end
end
