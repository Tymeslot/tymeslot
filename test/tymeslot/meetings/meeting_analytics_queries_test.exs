defmodule Tymeslot.Meetings.MeetingAnalyticsQueriesTest do
  @moduledoc false

  use Tymeslot.DataCase, async: true

  @moduletag :database
  @moduletag :queries

  alias Tymeslot.Meetings.MeetingAnalyticsQueries

  describe "count_bookings/3" do
    test "counts bookings for the organizer within the window" do
      user = insert(:user)
      other_user = insert(:user)
      now = DateTime.utc_now()
      from = DateTime.add(now, -3600, :second)
      to = DateTime.add(now, 3600, :second)
      base = DateTime.truncate(DateTime.add(now, 1, :day), :second)

      insert_meeting_at(user.id, base)
      insert_meeting_at(user.id, DateTime.add(base, 3600, :second))
      insert_meeting_at(other_user.id, base)

      assert MeetingAnalyticsQueries.count_bookings(user.id, from, to) == 2
      assert MeetingAnalyticsQueries.count_bookings(other_user.id, from, to) == 1
    end

    test "excludes bookings outside the date range" do
      user = insert(:user)
      now = DateTime.utc_now()
      base = DateTime.truncate(DateTime.add(now, 1, :day), :second)

      insert_meeting_at(user.id, base)

      past_from = DateTime.add(now, -7200, :second)
      past_to = DateTime.add(now, -3600, :second)

      assert MeetingAnalyticsQueries.count_bookings(user.id, past_from, past_to) == 0
    end

    test "returns 0 when the user has no bookings" do
      user = insert(:user)
      now = DateTime.utc_now()
      from = DateTime.add(now, -3600, :second)
      to = DateTime.add(now, 3600, :second)

      assert MeetingAnalyticsQueries.count_bookings(user.id, from, to) == 0
    end
  end

  describe "count_by_utm_source/3" do
    test "groups bookings by utm_source for the organizer" do
      user = insert(:user)
      now = DateTime.utc_now()
      from = DateTime.add(now, -3600, :second)
      to = DateTime.add(now, 3600, :second)
      base = DateTime.truncate(DateTime.add(now, 1, :day), :second)

      insert_meeting_at(user.id, base, utm_source: "linkedin")
      insert_meeting_at(user.id, DateTime.add(base, 3600, :second), utm_source: "linkedin")
      insert_meeting_at(user.id, DateTime.add(base, 7200, :second), utm_source: "twitter")

      result = MeetingAnalyticsQueries.count_by_utm_source(user.id, from, to)

      linkedin = Enum.find(result, &(&1.utm_source == "linkedin"))
      twitter = Enum.find(result, &(&1.utm_source == "twitter"))

      assert linkedin.bookings == 2
      assert twitter.bookings == 1
    end

    test "does not return a row for nil utm_source (direct/unknown)" do
      user = insert(:user)
      now = DateTime.utc_now()
      from = DateTime.add(now, -3600, :second)
      to = DateTime.add(now, 3600, :second)
      base = DateTime.truncate(DateTime.add(now, 1, :day), :second)

      insert_meeting_at(user.id, base, utm_source: nil)
      insert_meeting_at(user.id, DateTime.add(base, 3600, :second), utm_source: "linkedin")

      result = MeetingAnalyticsQueries.count_by_utm_source(user.id, from, to)

      assert length(result) == 1
      assert hd(result).utm_source == "linkedin"
    end

    test "returns only rows for the given organizer" do
      user = insert(:user)
      other_user = insert(:user)
      now = DateTime.utc_now()
      from = DateTime.add(now, -3600, :second)
      to = DateTime.add(now, 3600, :second)
      base = DateTime.truncate(DateTime.add(now, 1, :day), :second)

      insert_meeting_at(user.id, base, utm_source: "linkedin")
      insert_meeting_at(other_user.id, base, utm_source: "twitter")

      result = MeetingAnalyticsQueries.count_by_utm_source(user.id, from, to)

      assert length(result) == 1
      assert hd(result).utm_source == "linkedin"
    end
  end

  describe "group meetings in the attribution counts" do
    setup do
      user = insert(:user)
      now = DateTime.utc_now()

      %{
        user: user,
        slot: insert(:group_meeting, organizer_user: user, capacity: 5),
        from: DateTime.add(now, -3600, :second),
        to: DateTime.add(now, 3600, :second)
      }
    end

    defp counts(%{user: user, from: from, to: to}) do
      %{
        by_source:
          Map.new(
            MeetingAnalyticsQueries.count_by_utm_source(user.id, from, to),
            &{&1.utm_source, &1.bookings}
          ),
        converting: MeetingAnalyticsQueries.count_converting_visitors(user.id, from, to),
        converting_by_source:
          Map.new(
            MeetingAnalyticsQueries.converting_visitors_by_utm_source(user.id, from, to),
            &{&1.utm_source, &1.converting_visitors}
          )
      }
    end

    test "a slot from before seats held their attribution counts once, for its opener", ctx do
      old_slot =
        insert(:group_meeting,
          organizer_user: ctx.user,
          start_time: DateTime.add(ctx.slot.start_time, 1, :day),
          end_time: DateTime.add(ctx.slot.end_time, 1, :day),
          utm_source: "newsletter",
          visitor_hash: "opener"
        )

      insert(:participant, meeting: old_slot)
      insert(:participant, meeting: old_slot)

      assert counts(ctx) == %{
               by_source: %{"newsletter" => 1},
               converting: 1,
               converting_by_source: %{"newsletter" => 1}
             }

      # Someone joining it since is a booking of their own.
      insert(:participant, meeting: old_slot, utm_source: "newsletter", visitor_hash: "joiner")

      assert counts(ctx) == %{
               by_source: %{"newsletter" => 2},
               converting: 2,
               converting_by_source: %{"newsletter" => 2}
             }
    end

    test "a visitor with a seat and a one-to-one booking is one converting visitor", ctx do
      attribution = [utm_source: "newsletter", visitor_hash: "same"]
      insert(:participant, [meeting: ctx.slot] ++ attribution)
      insert_meeting_at(ctx.user.id, DateTime.add(ctx.slot.start_time, 2, :day), attribution)

      assert counts(ctx) == %{
               by_source: %{"newsletter" => 2},
               converting: 1,
               converting_by_source: %{"newsletter" => 1}
             }
    end

    test "leaves out a seat awaiting verification, one outside the window and another host's",
         ctx do
      attribution = [utm_source: "newsletter", visitor_hash: "hash"]

      insert(
        :participant,
        [meeting: ctx.slot, verification_deadline_at: DateTime.utc_now(:second)] ++ attribution
      )

      insert(
        :participant,
        [meeting: ctx.slot, booked_at: DateTime.add(DateTime.utc_now(:second), -2, :day)] ++
          attribution
      )

      insert(:participant, [meeting: insert(:group_meeting)] ++ attribution)

      assert counts(ctx) == %{by_source: %{}, converting: 0, converting_by_source: %{}}
    end
  end

  defp insert_meeting_at(organizer_id, start_time, extra \\ []) do
    attrs =
      [
        organizer_user_id: organizer_id,
        start_time: start_time,
        end_time: DateTime.add(start_time, 60, :minute)
      ] ++ extra

    insert(:meeting, attrs)
  end
end
