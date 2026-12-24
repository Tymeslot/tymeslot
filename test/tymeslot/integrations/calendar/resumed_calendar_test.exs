defmodule Tymeslot.Integrations.Calendar.ResumedCalendarTest do
  @moduledoc """
  A calendar its owner switches off and on again. While it is off it blocks
  nothing and shows nowhere. Switched on again it is synced at once, and one
  whose availability is read from the cache (a subscribed feed, Exchange)
  blocks from that moment with the events it last held, however long it was
  off, until a sync gets through.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Agenda
  alias Tymeslot.Availability.Offer
  alias Tymeslot.Bookings.Orchestrator
  alias Tymeslot.CalendarGrid
  alias Tymeslot.CalendarGrid.EffectiveVisibility
  alias Tymeslot.FreeBusy
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.OwnerActions
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Runtime.EventFetcher
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarCachePruneWorker
  alias Tymeslot.Workers.SyncCalDavCalendarWorker
  alias Tymeslot.Workers.SyncExchangeCalendarWorker
  alias Tymeslot.Workers.SyncGoogleCalendarWorker
  alias Tymeslot.Workers.SyncIcsCalendarWorker

  setup :verify_on_exit!

  setup do
    TestMocks.setup_all_mocks()

    stub(
      Tymeslot.CalendarMock,
      :get_events_for_range_fresh,
      &EventFetcher.get_events_for_range_fresh/3
    )

    %{user: user, profile: profile} = create_bookable_profile(timezone: "Etc/UTC")

    type = insert(:meeting_type, user: user, duration_minutes: 30, is_active: true)
    date = next_bookable_weekday()

    %{user: user, profile: profile, type: type, date: date}
  end

  describe "a calendar read from the cache" do
    for {provider, roles, worker} <- [
          {"ics_url", [EventRole.both()], SyncIcsCalendarWorker},
          {"exchange", ["busy_only", "display_only"], SyncExchangeCalendarWorker}
        ] do
      test "#{provider} blocks nothing while off, and again as soon as it is on", ctx do
        integration = insert(:calendar_integration, user: ctx.user, provider: unquote(provider))
        for role <- unquote(roles), do: cache_event(integration, ctx.date, role)

        assert_blocks_and_shows(ctx)

        assert {:ok, %{is_active: false}} = toggle(ctx.user, integration)
        assert :ok = perform_job(CalendarCachePruneWorker, %{})

        assert "2:00 PM" in offered_times(ctx)
        assert busy(ctx) == []
        assert Agenda.day_agenda(ctx.user, "Etc/UTC").next == nil
        assert found(ctx, integration) == []
        assert CalendarGrid.list_active_integrations(ctx.user.id) == []
        assert all_enqueued(worker: unquote(worker)) == []

        assert {:ok, %{is_active: true}} = toggle(ctx.user, integration)

        assert [%{args: %{"calendar_integration_id" => id}}] =
                 all_enqueued(worker: unquote(worker))

        assert id == integration.id

        # The sync has not run.
        assert_blocks_and_shows(ctx)
        assert ["Dentist"] = found(ctx, integration)
        assert {:error, :slot_taken} = submit(ctx)
      end
    end

    test "loses the events kept for it when it is deleted while off", ctx do
      integration = insert(:calendar_integration, user: ctx.user, provider: "ics_url")
      cache_event(integration, ctx.date, EventRole.both())

      assert {:ok, %{is_active: false}} = toggle(ctx.user, integration)
      assert :ok = perform_job(CalendarCachePruneWorker, %{})
      assert [_kept] = cached(integration)

      assert {:ok, _deleted} = OwnerActions.delete_integration(ctx.user.id, integration.id)
      assert cached(integration) == []
    end

    test "is switched on even when its sync cannot be requested", ctx do
      integration =
        insert(:calendar_integration, user: ctx.user, provider: "ics_url", is_active: false)

      cache_event(integration, ctx.date, EventRole.both())
      JobRefusal.refuse_inserts(JobRefusal.worker(SyncIcsCalendarWorker))
      LogCapture.attach(scope: :test)

      assert {:ok, %{is_active: true}} = toggle(ctx.user, integration)
      refute "2:00 PM" in offered_times(ctx)

      assert [%{meta: %{provider: "ics_url"} = meta}] =
               Enum.filter(
                 LogCapture.drain(),
                 &(LogCapture.message_text(&1.msg) =~ "sync could not be requested")
               )

      assert meta.integration_id == integration.id
    end
  end

  describe "a calendar read live" do
    for {provider, worker} <- [
          {"google", SyncGoogleCalendarWorker},
          {"caldav", SyncCalDavCalendarWorker}
        ] do
      test "#{provider} is emptied while off, and synced when it is switched on", ctx do
        integration = insert(:calendar_integration, user: ctx.user, provider: unquote(provider))
        cache_event(integration, ctx.date, EventRole.both())

        assert {:ok, %{is_active: false}} = toggle(ctx.user, integration)
        assert :ok = perform_job(CalendarCachePruneWorker, %{})
        assert cached(integration) == []

        assert {:ok, %{is_active: true}} = toggle(ctx.user, integration)
        assert [%{args: args}] = all_enqueued(worker: unquote(worker))
        assert args["calendar_integration_id"] == integration.id
      end
    end
  end

  describe "a source that is empty when its calendar is switched on again" do
    setup ctx do
      with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)

      integration =
        insert(:calendar_integration,
          user: ctx.user,
          provider: "ics_url",
          base_url: "https://feeds.example.com",
          username_encrypted: nil,
          password_encrypted: nil,
          subscription_url_encrypted: Encryption.encrypt("https://feeds.example.com/a.ics")
        )

      stub_feed(200, feed([ctx.date]))
      assert :ok = sweep(integration)
      refute "2:00 PM" in offered_times(ctx)

      %{integration: integration}
    end

    test "frees the times, also when the first sync after it fails", ctx do
      %{integration: integration} = ctx
      switch_off_and_on(ctx.user, integration)

      stub_feed(503, "")
      assert {:error, {:http_status, 503}} = sweep(integration)
      refute "2:00 PM" in offered_times(ctx)

      stub_feed(200, feed([]))
      assert :ok = sweep(integration)
      assert cached(integration) == []
      assert "2:00 PM" in offered_times(ctx)
    end

    test "is believed only until a sync has got through", ctx do
      %{integration: integration} = ctx
      switch_off_and_on(ctx.user, integration)

      # The sync asked for when it was switched on.
      [%{args: args}] = all_enqueued(worker: SyncIcsCalendarWorker)
      assert :ok = perform_job(SyncIcsCalendarWorker, args)

      stub_feed(200, feed([]))
      assert {:error, :empty_feed_with_populated_cache} = sweep(integration)
      refute "2:00 PM" in offered_times(ctx)
    end

    test "is not believed for a calendar that stayed on", ctx do
      stub_feed(200, feed([]))
      assert {:error, :empty_feed_with_populated_cache} = sweep(ctx.integration)
      refute "2:00 PM" in offered_times(ctx)
    end
  end

  defp switch_off_and_on(user, integration) do
    assert {:ok, %{is_active: false}} = toggle(user, integration)
    assert {:ok, %{is_active: true}} = toggle(user, integration)
  end

  # As the scheduled sweep starts it, with nothing saying who asked.
  defp sweep(integration),
    do: perform_job(SyncIcsCalendarWorker, %{"calendar_integration_id" => integration.id})

  defp stub_feed(status, body) do
    ReqTest.stub(:tymeslot_http, fn conn ->
      conn |> Conn.put_resp_content_type("text/calendar") |> Conn.send_resp(status, body)
    end)
  end

  defp feed(dates) do
    events =
      for date <- dates do
        day = Calendar.strftime(date, "%Y%m%d")

        """
        BEGIN:VEVENT
        UID:#{day}@example.com
        DTSTART:#{day}T140000Z
        DTEND:#{day}T143000Z
        SUMMARY:Dentist
        END:VEVENT
        """
      end

    "BEGIN:VCALENDAR\nVERSION:2.0\n#{events}END:VCALENDAR\n"
  end

  defp assert_blocks_and_shows(ctx) do
    times = offered_times(ctx)
    assert "1:00 PM" in times
    refute "2:00 PM" in times
    assert [{from, _to}] = busy(ctx)
    assert DateTime.compare(from, event_start(ctx.date)) == :eq
    assert %{title: "Dentist"} = Agenda.day_agenda(ctx.user, "Etc/UTC").next
  end

  defp cache_event(integration, date, role) do
    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider: integration.provider,
      role: role,
      summary: "Dentist",
      start_at: event_start(date),
      end_at: DateTime.add(event_start(date), 30, :minute)
    )
  end

  defp event_start(date), do: DateTime.new!(date, ~T[14:00:00.000000], "Etc/UTC")

  defp cached(integration),
    do: Repo.all_by(ProviderCalendarEventSchema, calendar_integration_id: integration.id)

  defp toggle(user, integration),
    do: OwnerActions.toggle_integration(user.id, integration.id)

  defp offered_times(%{profile: profile, type: type, date: date}) do
    request = %{profile: profile, user_timezone: "Etc/UTC", meeting_type: type}
    {:ok, times} = Offer.slots_for_date(request, Date.to_iso8601(date), 30)
    times
  end

  defp busy(%{profile: profile, date: date}) do
    start_at = event_start(date)

    FreeBusy.busy_intervals(
      profile,
      DateTime.add(start_at, -1, :hour),
      DateTime.add(start_at, 2, :hour)
    )
  end

  defp found(%{user: user}, integration) do
    %{events: events} =
      CalendarGrid.search_calendar(
        user.id,
        "Dentist",
        [integration],
        %EffectiveVisibility{},
        now: DateTime.utc_now()
      )

    Enum.map(events, & &1.title)
  end

  defp submit(%{user: user, type: type, date: date}) do
    Orchestrator.submit_booking(%{
      form_data: %{"name" => "Attendee", "email" => "attendee@example.com", "message" => ""},
      meeting_params: %{
        date: Date.to_iso8601(date),
        time: "14:00",
        duration: "30min",
        user_timezone: "Etc/UTC",
        organizer_user_id: user.id,
        meeting_type_id: type.id
      }
    })
  end
end
