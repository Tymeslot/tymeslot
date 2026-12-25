defmodule Tymeslot.CalendarGrid.RewrittenOccurrenceTest do
  @moduledoc """
  An event still shown after a write to its series is found again where a sync
  cached it, and no change is made to it before that.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar

  import Mox
  import Tymeslot.Test.AttendeeEmailDelivery, only: [insert_timed_event: 2]

  alias Ecto.Changeset
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.CalendarGrid.EditGuard
  alias Tymeslot.Repo

  @start ~U[2026-11-10 09:30:00.000000Z]

  setup :verify_on_exit!

  setup do
    user = insert(:user)
    %{user: user, google: insert(:calendar_integration, user: user, provider: "google")}
  end

  defp occurrence(integration, attrs \\ []) do
    attrs = Map.new(attrs)
    start = Map.get(attrs, :start_at, @start)

    insert_timed_event(
      integration,
      Map.to_list(
        Map.merge(
          %{
            provider: integration.provider,
            recurring_event_id: "standup",
            start_at: start,
            end_at: DateTime.add(start, 1, :hour),
            sync_state: "synced"
          },
          attrs
        )
      )
    )
  end

  defp next_day, do: DateTime.add(@start, 1, :day)

  test "an event whose row is still cached is kept, whatever else its series has", ctx do
    event = occurrence(ctx.google)
    occurrence(ctx.google, uid: "other")

    assert Changes.find_rewritten(%{event | start_at: next_day()}) == :kept
  end

  test "an event of no series is kept, cached or not", ctx do
    event = occurrence(ctx.google, recurring_event_id: nil)
    Repo.delete!(event)

    assert Changes.find_rewritten(event) == :kept
  end

  test "the occurrence at the event's start is found, not the one with its uid", ctx do
    event = occurrence(ctx.google, uid: "thursday")
    Repo.delete!(event)
    occurrence(ctx.google, uid: "thursday")
    friday = occurrence(ctx.google, uid: "friday", start_at: next_day())

    assert {:ok, %{id: id}} = Changes.find_rewritten(%{event | start_at: next_day()})
    assert id == friday.id
  end

  test "an all-day occurrence is found by its day", ctx do
    all_day = [all_day: true, start_date: ~D[2026-11-10], end_date: ~D[2026-11-11]]
    event = occurrence(ctx.google, all_day)
    Repo.delete!(event)
    occurrence(ctx.google, all_day ++ [uid: "other", start_date: ~D[2026-11-09]])
    again = occurrence(ctx.google, all_day)

    assert {:ok, %{id: id}} = Changes.find_rewritten(event)
    assert id == again.id
  end

  test "an event is gone until its series is cached again, and refuses changes", ctx do
    event = occurrence(ctx.google)
    Repo.delete!(event)
    assert Changes.find_rewritten(event) == :gone

    waiting = %{event | awaiting_sync: true}
    refusal = {:error, :unaddressable_occurrence}

    assert EditGuard.check(ctx.user.id, [ctx.google], waiting) == refusal
    assert EditGuard.check_timing(ctx.user.id, [ctx.google], waiting) == refusal
    assert EditGuard.transfer_gates(ctx.user.id, [ctx.google], waiting) == refusal
    assert EditGuard.write_gates(ctx.user.id, waiting, :delete) == refusal
    assert EditGuard.check(ctx.user.id, [ctx.google], event) == :ok
  end

  test "an event its series came back without is lost", ctx do
    event = occurrence(ctx.google)
    Repo.delete!(event)
    occurrence(ctx.google, uid: "friday", start_at: next_day())

    assert Changes.find_rewritten(event) == :lost
  end

  test "the row of the series itself is not taken for its first date", ctx do
    event = occurrence(ctx.google)
    Repo.delete!(event)
    itself = [uid: "series", recurring_event_id: nil, provider_event_id: "standup"]
    row = occurrence(ctx.google, itself ++ [recurrence_rule: "FREQ=DAILY"])

    assert Changes.find_rewritten(event) == :gone
    assert Changes.find_rewritten(%{event | start_at: next_day()}) == :gone

    # Made a single event by somebody else, it is the one date left.
    row |> Changeset.change(recurrence_rule: nil) |> Repo.update!()
    assert {:ok, %{id: id}} = Changes.find_rewritten(event)
    assert id == row.id
    assert Changes.find_rewritten(%{event | start_at: next_day()}) == :lost
  end

  for {provider, answer, moved_to} <- [
        {"google", {:ok, %{tail: %{uid: "tail", id: "tail-id"}}}, {:master, "tail-id"}},
        {"outlook", {:ok, %{tail: %{uid: "tail", id: "tail-id"}}}, {:master, "tail-id"}},
        {"google", :ok, {:master, "standup"}},
        {"caldav", {:ok, %{tail: %{uid: "tail", href: "/cal/tail.ics"}}},
         {:resource, "/cal/tail.ics"}},
        {"caldav", {:ok, %{document: "DOCUMENT"}}, {:resource, "/cal/standup.ics"}}
      ] do
    test "a #{provider} write answering #{inspect(answer)} says which series the event is in",
         %{user: user} do
      integration =
        insert(:calendar_integration,
          user: user,
          provider: unquote(provider),
          calendar_paths: ["/cal/"]
        )

      event = occurrence(integration, series_member(unquote(provider)))
      answer = unquote(Macro.escape(answer))
      expect(Tymeslot.CalendarMock, :update_event, fn _uid, _payload, _context -> answer end)

      assert {:ok, updated} =
               Changes.update_event(user.id, event, %{location: "Room 4"},
                 recurrence_scope: :following
               )

      assert updated.written_series == unquote(Macro.escape(moved_to))
      assert Changes.find_rewritten(updated) == :gone
    end
  end

  defp series_member("caldav"),
    do: [
      recurring_event_id: nil,
      recurrence_rule: "FREQ=DAILY",
      uid: "standup_20261110T093000",
      provider_event_id: "/cal/standup.ics",
      provider_metadata: %{"uid" => "standup"}
    ]

  defp series_member(_provider),
    do: [
      uid: "standup_20261110T093000Z",
      provider_metadata: %{"originalStart" => DateTime.to_iso8601(@start)}
    ]
end
