defmodule Tymeslot.Integrations.Calendar.Outlook.ManyCalendarsReadTest do
  @moduledoc """
  The live read behind the booking page and the booking submit, for a host
  with more blocking Outlook calendars than Graph serves at once.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.FreeBusy
  alias Tymeslot.Integrations.Calendar.Runtime.EventFetcher

  @from ~U[2030-06-01 00:00:00Z]
  @to ~U[2030-06-30 00:00:00Z]

  setup :verify_on_exit!

  setup do
    user = insert(:user)
    profile = insert(:profile, user: user)

    insert(:calendar_integration,
      user: user,
      provider: "outlook",
      calendar_list:
        for(
          n <- 1..7,
          do: %{id: "cal-#{n}", name: "Calendar #{n}", selected: true, primary: n == 1}
        )
    )

    %{user: user, profile: profile}
  end

  # The read in progress reports itself and waits, so the test sees how many
  # are under way together.
  defp hold_reads do
    test_pid = self()

    stub(OutlookCalendarAPIMock, :list_events, fn _integration, id, _from, _to ->
      send(test_pid, {:reading, self()})

      receive do
        :answer -> {:ok, [graph_event(id)]}
      end
    end)
  end

  defp release(0), do: :ok

  defp release(left) do
    under_way =
      for _read <- 1..min(left, 3) do
        assert_receive {:reading, pid}, 1_000
        pid
      end

    refute_receive {:reading, _pid}, 50
    Enum.each(under_way, &send(&1, :answer))
    release(left - length(under_way))
  end

  test "the booking page reads three calendars at a time, and all of them", %{user: user} do
    hold_reads()

    read = Task.async(fn -> EventFetcher.get_events_for_range_fresh(user.id, @from, @to) end)
    release(7)

    assert {:ok, events} = Task.await(read)
    assert length(events) == 7
  end

  test "the free/busy feed reads three calendars at a time", %{profile: profile} do
    hold_reads()

    read = Task.async(fn -> FreeBusy.feed(profile, now: @from) end)
    # The default calendar is answered from the cache.
    release(6)

    assert {:ok, feed} = Task.await(read)
    assert feed =~ "BEGIN:VFREEBUSY"
  end

  test "a calendar Graph throttles for a moment does not leave the page without times", %{
    user: user
  } do
    {:ok, throttled} = Agent.start_link(fn -> true end)

    stub(OutlookCalendarAPIMock, :list_events, fn _integration, id, _from, _to ->
      if id == "cal-5" and Agent.get_and_update(throttled, &{&1, false}),
        do: {:error, :rate_limited, "retry_after:1"},
        else: {:ok, [graph_event(id)]}
    end)

    assert {:ok, events} = EventFetcher.get_events_for_range_fresh(user.id, @from, @to)
    assert length(events) == 7
  end

  defp graph_event(id),
    do: %{
      "id" => "event-#{id}",
      "iCalUId" => "ical-#{id}",
      "showAs" => "busy",
      "start" => %{"dateTime" => "2030-06-03T09:00:00", "timeZone" => "UTC"},
      "end" => %{"dateTime" => "2030-06-03T10:00:00", "timeZone" => "UTC"}
    }
end
