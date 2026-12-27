defmodule Tymeslot.Polls.SlotHealthTest do
  use Tymeslot.DataCase, async: true

  @moduletag :unit
  @moduletag :polls

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Availability.Bookability
  alias Tymeslot.Polls.SlotHealth
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  # Tomorrow at a fixed UTC wall-clock time, truncated to seconds.
  defp at(hour) do
    Date.utc_today()
    |> Date.add(1)
    |> DateTime.new!(Time.new!(hour, 0, 0), "Etc/UTC")
  end

  defp event(start_time, end_time, extra \\ %{}) do
    Map.merge(
      %{summary: "Busy", start_time: start_time, end_time: end_time},
      extra
    )
  end

  describe "check/1" do
    test "flags overlapping slots as :conflict and free slots as :ok" do
      poll = insert(:poll)

      conflicting =
        insert(:poll_time_slot,
          poll: poll,
          start_time: at(10),
          end_time: at(11),
          position: 0
        )

      free =
        insert(:poll_time_slot,
          poll: poll,
          start_time: at(14),
          end_time: at(15),
          position: 1
        )

      # A blocking event overlapping only the 10:00 slot.
      TestMocks.setup_calendar_mocks(
        events: [event(DateTime.add(at(10), 30, :minute), DateTime.add(at(11), 30, :minute))]
      )

      poll = %{poll | time_slots: [conflicting, free]}

      assert SlotHealth.check(poll) == %{conflicting.id => :conflict, free.id => :ok}
    end

    test "a cancelled event does not cause a conflict" do
      poll = insert(:poll)

      slot =
        insert(:poll_time_slot,
          poll: poll,
          start_time: at(10),
          end_time: at(11),
          position: 0
        )

      # Event overlaps the slot but is cancelled, so blocking?/1 filters it out.
      TestMocks.setup_calendar_mocks(events: [event(at(10), at(11), %{status: "cancelled"})])

      poll = %{poll | time_slots: [slot]}

      assert SlotHealth.check(poll) == %{slot.id => :ok}
    end

    test "a transparent (free) event does not cause a conflict" do
      poll = insert(:poll)

      slot =
        insert(:poll_time_slot,
          poll: poll,
          start_time: at(10),
          end_time: at(11),
          position: 0
        )

      TestMocks.setup_calendar_mocks(
        events: [event(at(10), at(11), %{transparency: "transparent"})]
      )

      poll = %{poll | time_slots: [slot]}

      assert SlotHealth.check(poll) == %{slot.id => :ok}
    end

    test "every slot is :unknown when the calendar fetch fails" do
      poll = insert(:poll)

      slot_a =
        insert(:poll_time_slot,
          poll: poll,
          start_time: at(10),
          end_time: at(11),
          position: 0
        )

      slot_b =
        insert(:poll_time_slot,
          poll: poll,
          start_time: at(14),
          end_time: at(15),
          position: 1
        )

      TestMocks.setup_calendar_mocks(result: {:error, :all_calendars_unavailable})

      poll = %{poll | time_slots: [slot_a, slot_b]}

      assert SlotHealth.check(poll) == %{slot_a.id => :unknown, slot_b.id => :unknown}
    end

    test "an all-day event blocks the host's local day" do
      profile = insert(:profile, timezone: "Australia/Sydney")
      poll = insert(:poll, user: profile.user)
      holiday = Date.add(Date.utc_today(), 1)

      # Midday UTC on the holiday's date is the evening of the host's day.
      inside =
        insert(:poll_time_slot,
          poll: poll,
          start_time: DateTime.new!(holiday, ~T[02:00:00], "Etc/UTC"),
          end_time: DateTime.new!(holiday, ~T[03:00:00], "Etc/UTC"),
          position: 0
        )

      # 22:00 UTC on the holiday's date is the next morning in Sydney.
      after_holiday =
        insert(:poll_time_slot,
          poll: poll,
          start_time: DateTime.new!(holiday, ~T[22:00:00], "Etc/UTC"),
          end_time: DateTime.new!(holiday, ~T[23:00:00], "Etc/UTC"),
          position: 1
        )

      TestMocks.setup_calendar_mocks(
        events: [event(holiday, Date.add(holiday, 1), %{all_day: true})]
      )

      poll = %{poll | time_slots: [inside, after_holiday]}

      assert SlotHealth.check(poll) == %{inside.id => :conflict, after_holiday.id => :ok}
    end

    test "an all-day event outside the slots' UTC days still blocks the host's local day" do
      profile = insert(:profile, timezone: "Pacific/Honolulu")
      poll = insert(:poll, user: profile.user)
      holiday = Date.add(Date.utc_today(), 1)
      next_utc_day = Date.add(holiday, 1)

      # 15:00 on the holiday in Honolulu is 01:00 UTC the next day.
      slot =
        insert(:poll_time_slot,
          poll: poll,
          start_time: DateTime.new!(next_utc_day, ~T[01:00:00], "Etc/UTC"),
          end_time: DateTime.new!(next_utc_day, ~T[02:00:00], "Etc/UTC"),
          position: 0
        )

      # Like a provider, the stub answers only for the days it is asked about,
      # reading the event's dates as UTC days.
      stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, from, to ->
        if Date.compare(from, holiday) != :gt and Date.compare(to, holiday) != :lt do
          {:ok, [event(holiday, Date.add(holiday, 1), %{all_day: true})]}
        else
          {:ok, []}
        end
      end)

      assert SlotHealth.check(%{poll | time_slots: [slot]}) == %{slot.id => :conflict}
    end

    test "the organiser's Treat as Busy makes a free all-day event a conflict" do
      %{poll: poll, slot: slot, integration: integration, row: row} =
        treat_as_setup("transparent")

      TestMocks.setup_calendar_mocks(events: [live(row)])
      assert SlotHealth.check(poll) == %{slot.id => :ok}

      :ok = Bookability.set(poll.user_id, integration.id, row.uid, true)

      assert SlotHealth.check(poll) == %{slot.id => :conflict}
    end

    test "the organiser's Treat as Free clears a busy all-day event's conflict" do
      %{poll: poll, slot: slot, integration: integration, row: row} = treat_as_setup("opaque")

      TestMocks.setup_calendar_mocks(events: [live(row)])
      assert SlotHealth.check(poll) == %{slot.id => :conflict}

      :ok = Bookability.set(poll.user_id, integration.id, row.uid, false)

      assert SlotHealth.check(poll) == %{slot.id => :ok}
    end

    test "returns an empty map for a poll with no slots" do
      assert SlotHealth.booked(%{user_id: 1, time_slots: []}) == %{}

      assert SlotHealth.check(%{time_slots: []}) == %{}
    end
  end

  describe "a slot another booking holds" do
    setup do
      TestMocks.setup_calendar_mocks(events: [])
      poll = insert(:poll)

      [slot, free] =
        for {hour, position} <- [{10, 0}, {14, 1}] do
          insert(:poll_time_slot,
            poll: poll,
            start_time: at(hour),
            end_time: at(hour + 1),
            position: position
          )
        end

      %{poll: %{poll | time_slots: [slot, free]}, slot: slot, free: free}
    end

    for status <- [:confirmed, :pending, :awaiting_approval] do
      test "is :taken by one that is #{status}", %{poll: poll, slot: slot, free: free} do
        booking(poll, unquote(status), at(10), at(11))

        assert SlotHealth.check(poll) == %{slot.id => :taken, free.id => :ok}
      end
    end

    for status <- [:awaiting_payment, :awaiting_verification] do
      test "is :held by one that is #{status}", %{poll: poll, slot: slot, free: free} do
        booking(poll, unquote(status), at(10), at(11))

        assert SlotHealth.check(poll) == %{slot.id => :held, free.id => :ok}
      end
    end

    test "is :taken when only one of its bookings is unsettled", %{poll: poll, slot: slot} do
      half_past = DateTime.add(at(10), 30, :minute)
      booking(poll, :awaiting_payment, at(10), half_past)
      booking(poll, :confirmed, half_past, at(11))

      assert SlotHealth.check(poll)[slot.id] == :taken
    end

    test "is free of a cancelled booking, one that only touches it, and another host's", %{
      poll: poll,
      slot: slot,
      free: free
    } do
      booking(poll, :cancelled, at(10), at(11))
      booking(poll, :confirmed, at(9), at(10))
      booking(insert(:poll), :confirmed, at(10), at(11))

      assert SlotHealth.check(poll) == %{slot.id => :ok, free.id => :ok}
    end

    # A confirmed booking is an event on the host's calendar as well.
    test "says so rather than naming a calendar conflict", %{poll: poll, slot: slot, free: free} do
      TestMocks.setup_calendar_mocks(events: [event(at(10), at(11)), event(at(14), at(15))])
      booking(poll, :confirmed, at(10), at(11))

      assert SlotHealth.check(poll) == %{slot.id => :taken, free.id => :conflict}
    end

    test "says so when the calendar cannot be read", %{poll: poll, slot: slot, free: free} do
      booking(poll, :confirmed, at(10), at(11))
      expected = %{slot.id => :taken, free.id => :unknown}

      TestMocks.setup_calendar_mocks(result: {:error, :all_calendars_unavailable})
      assert SlotHealth.check(poll) == expected

      stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _from, _to ->
        raise "provider blew up"
      end)

      assert SlotHealth.check_within(poll, 5_000) == expected
    end
  end

  describe "check_within/2" do
    setup do
      poll = insert(:poll)

      slot =
        insert(:poll_time_slot, poll: poll, start_time: at(10), end_time: at(11), position: 0)

      %{poll: %{poll | time_slots: [slot]}, slot: slot}
    end

    test "returns the check's result when it finishes in time", %{poll: poll, slot: slot} do
      TestMocks.setup_calendar_mocks(events: [event(at(10), at(11))])

      assert SlotHealth.check_within(poll, 5_000) == %{slot.id => :conflict}
    end

    test "every slot is :unknown when the check outlasts the timeout", %{poll: poll, slot: slot} do
      test_pid = self()

      stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _from, _to ->
        send(test_pid, :fetch_started)

        receive do
          :never -> {:ok, [event(at(10), at(11))]}
        end
      end)

      # The fetch never answers, so the timeout decides however long it is;
      # it only has to outlast the check reaching the fetch on a loaded machine.
      assert SlotHealth.check_within(poll, 1_000) == %{slot.id => :unknown}
      assert_received :fetch_started
    end

    test "every slot is :unknown when the check crashes", %{poll: poll, slot: slot} do
      stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _from, _to ->
        raise "provider blew up"
      end)

      assert SlotHealth.check_within(poll, 5_000) == %{slot.id => :unknown}
    end
  end

  defp booking(poll, status, start_time, end_time) do
    insert(:meeting,
      organizer_user_id: poll.user_id,
      status: status,
      start_time: start_time,
      end_time: end_time
    )
  end

  # A poll with one slot on an all-day event the host's calendar caches, and
  # the live fetch hands out under the same uid.
  defp treat_as_setup(transparency) do
    profile = insert(:profile, timezone: "Etc/UTC")
    poll = insert(:poll, user: profile.user)
    integration = insert(:calendar_integration, user: profile.user, is_active: true)
    day = Date.add(Date.utc_today(), 1)

    row =
      insert(:provider_calendar_event,
        calendar_integration: integration,
        all_day: true,
        start_date: day,
        end_date: Date.add(day, 1),
        start_at: nil,
        end_at: nil,
        transparency: transparency
      )

    slot =
      insert(:poll_time_slot,
        poll: poll,
        start_time: DateTime.new!(day, ~T[10:00:00], "Etc/UTC"),
        end_time: DateTime.new!(day, ~T[11:00:00], "Etc/UTC"),
        position: 0
      )

    %{poll: %{poll | time_slots: [slot]}, slot: slot, integration: integration, row: row}
  end

  defp live(row),
    do:
      event(row.start_date, row.end_date, %{
        uid: row.uid,
        all_day: true,
        transparency: row.transparency
      })
end
