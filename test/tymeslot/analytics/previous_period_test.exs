defmodule Tymeslot.Analytics.PreviousPeriodTest do
  use Tymeslot.DataCase, async: true

  @moduletag :analytics
  @moduletag :database

  import Tymeslot.Factory

  alias Tymeslot.Analytics.EventSchema
  alias Tymeslot.Analytics.PreviousPeriod
  alias Tymeslot.Repo

  # A 7-day window starting here is compared with 3 to 10 June.
  @window_from ~U[2026-06-10 12:00:00Z]
  @previous_from ~U[2026-06-03 12:00:00Z]

  setup do
    %{user: insert(:user, inserted_at: ~U[2026-01-01 00:00:00Z])}
  end

  defp visit_at(user, visitor_hash, inserted_at) do
    Repo.insert!(%EventSchema{
      event_type: "booking_page_view",
      path: "/x",
      user_id: user.id,
      visitor_hash: visitor_hash,
      tracking_params: %{},
      inserted_at: inserted_at
    })
  end

  defp booking_at(user, visitor_hash, inserted_at) do
    insert(:meeting,
      organizer_user_id: user.id,
      visitor_hash: visitor_hash,
      start_time: DateTime.add(inserted_at, 30, :day),
      end_time: DateTime.add(inserted_at, 30 * 24 + 1, :hour),
      inserted_at: inserted_at
    )
  end

  # Another organiser's page view, old enough to show that collection had
  # started before the previous period.
  defp collecting_since(at), do: visit_at(insert(:user), "elsewhere", at)

  test "counts only the period of the same length just before the window", %{user: user} do
    collecting_since(~U[2026-05-01 00:00:00.000000Z])

    visit_at(user, "too-early", ~U[2026-06-03 11:59:59.999999Z])
    visit_at(user, "a", ~U[2026-06-03 12:00:00.000000Z])
    visit_at(user, "a", ~U[2026-06-05 09:00:00.000000Z])
    visit_at(user, "b", ~U[2026-06-10 11:59:59.999999Z])
    visit_at(user, "in-the-window", ~U[2026-06-10 12:00:00.000000Z])

    booking_at(user, "too-early", ~U[2026-06-03 11:59:59Z])
    booking_at(user, "a", @previous_from)
    booking_at(user, nil, ~U[2026-06-10 11:59:59Z])
    booking_at(user, "in-the-window", @window_from)

    assert PreviousPeriod.counts(user.id, @window_from, 7) == %{
             visits: 3,
             unique_visitors: 2,
             converting_visitors: 1,
             bookings: 2
           }
  end

  test "counts a quiet period as zero when it is on record", %{user: user} do
    collecting_since(~U[2026-06-03 12:00:00.000000Z])

    assert PreviousPeriod.counts(user.id, @window_from, 7) == %{
             visits: 0,
             unique_visitors: 0,
             converting_visitors: 0,
             bookings: 0
           }
  end

  test "leaves out the visits when the oldest event is younger than the period", %{user: user} do
    visit_at(user, "a", ~U[2026-06-03 12:00:00.000001Z])
    booking_at(user, "a", ~U[2026-06-05 09:00:00Z])

    assert PreviousPeriod.counts(user.id, @window_from, 7) == %{
             visits: nil,
             unique_visitors: nil,
             converting_visitors: nil,
             bookings: 1
           }
  end

  test "leaves out the visits when no event is on record", %{user: user} do
    assert %{visits: nil, bookings: 0} = PreviousPeriod.counts(user.id, @window_from, 7)
  end

  test "has nothing to compare for an organiser who signed up during the period" do
    collecting_since(~U[2026-05-01 00:00:00.000000Z])
    user = insert(:user, inserted_at: ~U[2026-06-03 12:00:01Z])
    visit_at(user, "a", ~U[2026-06-05 09:00:00.000000Z])
    booking_at(user, "a", ~U[2026-06-05 09:00:00Z])

    assert PreviousPeriod.counts(user.id, @window_from, 7) == %{
             visits: nil,
             unique_visitors: nil,
             converting_visitors: nil,
             bookings: nil
           }
  end
end
