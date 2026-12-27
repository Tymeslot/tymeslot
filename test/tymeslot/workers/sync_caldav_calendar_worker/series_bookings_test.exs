defmodule Tymeslot.Workers.SyncCalDavCalendarWorker.SeriesBookingsTest do
  @moduledoc """
  What a CalDAV sync does with a booking whose event the host made into a
  series: it follows the series as a whole, never one occurrence of it.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integration

  import Tymeslot.CalDAVMissingBookingHelpers
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Test.CalDAVAccountStub

  @booking booking_uid()
  @unselected unselected()
  # With the event that stays, few enough for the deletion breaker.
  @weekly "FREQ=WEEKLY;COUNT=3"

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    :ok
  end

  for {tier, label} <- [{3, "a full listing"}, {1, "a delta"}] do
    describe "read by #{label}, a booking made into a series" do
      setup do
        {integration, meeting} = repeating(unquote(tier))
        %{integration: integration, meeting: meeting}
      end

      test "is cancelled and its guest told once the whole series is deleted", ctx do
        occurrences = series_uids(ctx.integration)
        serve(gone())

        assert {:snooze, wait} = sync(ctx.integration)
        assert_kept(ctx.meeting, path1())
        assert series_uids(ctx.integration) == occurrences

        later(wait)
        assert :ok = sync(ctx.integration)

        assert_cancelled(ctx.meeting)
        assert series_uids(ctx.integration) == []
      end

      test "stands while an occurrence written since the server was asked is left", ctx do
        kept = "#{@booking}_other-date"
        insert_confirmed_events(ctx.integration, path2(), [kept])

        Repo.update_all(from(e in ProviderCalendarEventSchema, where: e.uid == ^kept),
          set: [
            provider_metadata: %{"uid" => @booking},
            synced_at: DateTime.add(DateTime.utc_now(:microsecond), 1, :hour)
          ]
        )

        serve(gone())

        assert :ok = sync(ctx.integration)
        assert_kept(ctx.meeting, path1())
        refute_received {:dav_report, _path, _uid}
      end

      test "follows the series to a calendar that is not synced", ctx do
        moved = {"#{@unselected}moved.ics", series_of(ctx.meeting, @weekly)}
        serve(Map.put(gone(), :resources, %{@unselected => [moved]}))

        assert :ok = sync(ctx.integration)

        assert_kept(ctx.meeting, @unselected)
        assert series_uids(ctx.integration) == []
      end

      test "follows the series to a calendar read after its old one", ctx do
        serve_series("#{path2()}moved.ics", series_of(ctx.meeting, @weekly), gone())

        assert :ok = sync(ctx.integration)

        assert_kept(ctx.meeting, path2())
        assert length(series_uids(ctx.integration)) == 3
      end

      test "stands when the occurrence at its own time is removed", ctx do
        exdate = "EXDATE:#{Calendar.strftime(ctx.meeting.start_time, "%Y%m%dT%H%M%SZ")}"
        serve_series(href(), series_of(ctx.meeting, @weekly, [exdate]))

        assert :ok = sync(ctx.integration)

        assert_kept(ctx.meeting, path1())
        assert length(series_uids(ctx.integration)) == 2
        refute_received {:dav_report, _path, _uid}
      end

      test "stands when every occurrence is moved to another hour", ctx do
        moved = %{ctx.meeting | start_time: DateTime.add(ctx.meeting.start_time, 2, :hour)}
        serve_series(href(), series_of(moved, @weekly))

        assert :ok = sync(ctx.integration)

        assert_kept(ctx.meeting, path1())
        assert length(series_uids(ctx.integration)) == 3
        refute_received {:dav_report, _path, _uid}
      end

      test "stands when it is made a single event again", ctx do
        serve_series(href(), ical_of(ctx.meeting))

        assert :ok = sync(ctx.integration)

        assert_kept(ctx.meeting, path1())
        assert series_uids(ctx.integration) == [@booking]
      end
    end
  end

  # The listing asks for a window, so it leaves such a series out like a
  # deleted one; only the server can tell them apart.
  test "a series left with no occurrence in the window that is read keeps its booking" do
    {integration, meeting} = repeating(3)
    far = %{meeting | start_time: DateTime.add(meeting.start_time, 1000, :day)}

    # Held by the calendar, but not by its listing.
    listing = account(%{})
    account = account(%{resources: %{path1() => [{href(), series_of(far, @weekly)}]}})

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, _conn} = Conn.read_body(conn)
      CalDAVAccountStub.serve(conn, if(body =~ "text-match", do: account, else: listing))
    end)

    assert :ok = sync(integration)

    assert_kept(meeting, path1())
    assert_searched([path1()])
    assert series_uids(integration) == []
  end

  test "the host is told again of a series that came back and is missing again" do
    {integration, meeting} = repeating(3)
    refused = Map.put(gone(), :failing, %{@unselected => 403})
    serve(refused)
    sync_until_settled(integration)
    assert_kept_and_host_told(meeting, path1())
    assert Repo.reload!(meeting).missing_event_notice

    serve_series(href(), series_of(meeting, @weekly))
    assert :ok = sync(integration)

    refute Repo.reload!(meeting).missing_event_notice
  end

  defp repeating(tier) do
    integration = integration(tier)
    meeting = booking(integration, path1())
    serve_series(href(), series_of(meeting, @weekly))

    assert :ok = sync(integration)
    assert length(series_uids(integration)) == 3
    refute @booking in cached_uids(integration)

    {integration, meeting}
  end

  defp href, do: "#{path1()}#{@booking}.ics"

  defp gone, do: %{deltas: %{path1() => deleted()}}

  # The series at `href` as the listing and the delta of its calendar have it.
  defp serve_series(href, ical, account \\ %{deltas: %{}}) do
    path = Path.dirname(href) <> "/"

    account
    |> Map.put(:resources, %{path => [{href, ical}]})
    |> put_in([:deltas, path], %{changed: [{href, ical}]})
    |> serve()
  end

  defp series_of(meeting, rule, lines \\ []),
    do: series_ical(@booking, meeting.start_time, rule, lines)

  defp series_uids(integration),
    do: integration |> cached_uids() |> Enum.filter(&String.starts_with?(&1, @booking))
end
