defmodule Tymeslot.Workers.SyncCalDavCalendarWorker.RescheduledMissingBookingTest do
  @moduledoc """
  The host deletes a booking's event, and the booker reschedules while the
  syncs that find it missing are still looking for it. What the server says is
  about the event as it was, so the booking stands at its new time.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integration

  import Tymeslot.CalDAVMissingBookingHelpers
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalDAV.MissingBookings

  @booking booking_uid()

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    :ok
  end

  for {read, tier} <- ["a full listing": 3, "a delta": 1] do
    describe "an event missing from #{read}, its booking moved during the lookup" do
      setup do
        integration = integration(unquote(tier))
        meeting = booking(integration, path1())
        missing = %{deltas: %{path1() => deleted()}}
        serve(missing)
        assert {:snooze, wait} = sync(integration)
        later(wait)

        # Nothing but the booking has moved: its job has yet to write the event.
        serve(Map.put(missing, :on_report, fn -> reschedule(meeting) end))
        assert {:snooze, wait} = sync(integration)

        %{integration: integration, meeting: meeting, missing: missing, wait: wait}
      end

      test "stands at its new time, with the event still to be looked for", ctx do
        assert_stands_at_new_time(ctx.meeting)
        assert @booking in cached_uids(ctx.integration)
      end

      test "is given the whole wait again for the event at its new time", ctx do
        later(MissingBookings.settle_seconds() - 10)
        serve(ctx.missing)
        assert {:snooze, _wait} = sync(ctx.integration)

        assert_stands_at_new_time(ctx.meeting)
      end

      test "stands once its event is written at the new time", ctx do
        later(ctx.wait)
        written = {"#{path1()}#{@booking}.ics", ical_of(Repo.reload!(ctx.meeting))}

        serve(%{
          resources: %{path1() => [written]},
          deltas: %{path1() => %{changed: [written]}}
        })

        assert :ok = sync(ctx.integration)
        assert_stands_at_new_time(ctx.meeting)
      end

      test "is cancelled when the event at its new time stays missing too", ctx do
        later(ctx.wait)
        serve(ctx.missing)
        assert :ok = sync(ctx.integration)

        assert_cancelled(ctx.meeting)
      end
    end
  end

  # The event missing at the first sync is the one at the old time.
  test "a booking moved between two syncs is given the whole wait again" do
    integration = integration(3)
    meeting = booking(integration, path1())
    serve(%{})
    assert {:snooze, wait} = sync(integration)

    later(wait)
    reschedule(meeting)
    assert {:snooze, wait} = sync(integration)
    assert_stands_at_new_time(meeting)

    later(wait)
    assert :ok = sync(integration)
    assert_cancelled(meeting)
  end

  test "a booking not asked about for want of time is given the whole wait again" do
    integration = integration(3)

    asked_first =
      for n <- 1..2, do: booking(integration, path1(), "booking-#{n}@test", 30 + 5 * n)

    others = for n <- 1..3, do: "other-#{n}@test"
    insert_confirmed_events(integration, path1(), others)
    resources = %{path1() => Enum.map(others, &resource(path1(), &1))}

    serve(%{resources: resources})
    assert {:snooze, wait} = sync(integration)
    later(wait)

    # The first lookup takes the whole budget, whichever booking it is for.
    serve(%{
      resources: resources,
      on_report: fn ->
        later(70)
        Enum.each(asked_first, &reschedule/1)
      end
    })

    assert {:snooze, _wait} = sync(integration)
    Enum.each(asked_first, &assert_stands_at_new_time/1)

    serve(%{resources: resources})
    assert {:snooze, _wait} = sync(integration)
    Enum.each(asked_first, &assert_stands_at_new_time/1)
  end

  defp reschedule(meeting) do
    start_time = new_time(meeting)

    meeting
    |> Changeset.change(
      start_time: start_time,
      end_time: DateTime.add(start_time, 1, :hour),
      updated_at: DateTime.truncate(Clock.utc_now(), :second)
    )
    |> Repo.update!()
  end

  defp new_time(meeting), do: DateTime.add(meeting.start_time, 1, :day)

  defp assert_stands_at_new_time(meeting) do
    assert_kept(meeting, path1())
    assert Repo.reload!(meeting).start_time == new_time(meeting)
  end
end
