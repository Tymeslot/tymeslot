defmodule Tymeslot.Integrations.Calendar.SystemPauseTest do
  @moduledoc """
  A calendar the nightly auto-pause gave up on is not treated as an empty one:
  one read live closes the booking page, a subscribed feed or an Exchange
  mailbox goes on blocking with its last known events, and either ends only
  when the owner reconnects it, switches it off or deletes it.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :integration
  @moduletag :capture_log

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.WorkerTestHelpers, only: [insert_unhealthy_health_row: 4]

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Availability.Offer
  alias Tymeslot.Bookings.Errors
  alias Tymeslot.FreeBusy
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Calendar.OwnerActions
  alias Tymeslot.Integrations.Calendar.Primary
  alias Tymeslot.Integrations.Calendar.Reconnection
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Integrations.Calendar.Runtime.EventFetcher
  alias Tymeslot.Integrations.HealthCheck
  alias Tymeslot.Integrations.HealthCheck.AutoPause
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateQueries
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateSchema
  alias Tymeslot.Profiles.ProfileQueries
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarCachePruneWorker
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  setup do
    TestMocks.setup_all_mocks()

    stub(
      Tymeslot.CalendarMock,
      :get_events_for_range_fresh,
      &EventFetcher.get_events_for_range_fresh/3
    )

    # A Google calendar here is one that has stopped answering.
    stub(GoogleCalendarAPIMock, :list_primary_events, fn _integration, _start, _end ->
      {:error, :unauthorized, "Token has been expired or revoked"}
    end)

    %{user: user, profile: profile} = create_bookable_profile(timezone: "Etc/UTC")
    %{user: user, profile: profile, date: next_bookable_weekday()}
  end

  # The 2 PM event the cache last held.
  defp cache_event(integration, date) do
    start_at = DateTime.new!(date, ~T[14:00:00.000000], "Etc/UTC")

    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider: integration.provider,
      role: if(integration.provider == "exchange", do: "busy_only", else: EventRole.both()),
      start_at: start_at,
      end_at: DateTime.add(start_at, 1800, :second)
    )
  end

  defp over_threshold(user, integration, changes \\ []) do
    row =
      insert_unhealthy_health_row(user, :calendar, integration.id,
        became_unhealthy_at: DateTime.add(DateTime.utc_now(), -15, :day)
      )

    row |> Changeset.change(changes) |> Repo.update!()
  end

  # The first calendar, which the probe asks, only shows; the second blocks.
  defp two_calendars(user) do
    insert(:calendar_integration,
      user: user,
      provider: "caldav",
      base_url: "https://dav.example.com",
      calendar_paths: ["/cal/show/", "/cal/work/"],
      calendar_list: [
        %{id: "/cal/show/", path: "/cal/show/", selected: true, blocks_availability: false},
        %{id: "/cal/work/", path: "/cal/work/", selected: true}
      ],
      updated_at: DateTime.add(DateTime.utc_now(:second), -1, :day)
    )
  end

  # A server whose calendars answer a read with the status `status_of` gives
  # for their path, or, for nil, as empty ones.
  defp serve(status_of) do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})

    ReqTest.stub(:tymeslot_http, fn conn ->
      case status_of.(conn.request_path) do
        nil -> CalDAVAccountStub.serve(conn, %{})
        status -> Conn.send_resp(conn, status, "")
      end
    end)
  end

  defp pause(user, integration) do
    over_threshold(user, integration)
    :ok = AutoPause.run()
    paused = Repo.reload!(integration)
    assert %{is_active: true, paused_by_system_at: %DateTime{}} = paused
    paused
  end

  defp offer(profile, date) do
    Offer.slots_for_date(
      %{profile: profile, user_timezone: "Etc/UTC", meeting_type: nil},
      Date.to_iso8601(date),
      "30min"
    )
  end

  defp primary_id(user) do
    {:ok, profile} = ProfileQueries.get_by_user_id(user.id)
    profile.primary_calendar_integration_id
  end

  defp discover(_provider, url, username, password) do
    {:ok,
     %{
       calendars: [%{"id" => "/cal/alice/", "path" => "/cal/alice/"}],
       discovery_credentials: %{url: url, username: username, password: password}
     }}
  end

  defp reconnect(integration) do
    {:ok, :needs_calendar_selection, payload} =
      Reconnection.reconnect(
        integration,
        %{"url" => integration.base_url, "username" => "alice", "password" => "new"},
        discover: &discover/4
      )

    Reconnection.finalise_account_change(integration, payload, ["/cal/alice/"])
  end

  describe "which calendars the nightly run pauses" do
    for provider <- ~w(caldav ics_url exchange google outlook) do
      test "not a flagged #{provider} calendar past the threshold", %{user: user} do
        integration =
          insert(:calendar_integration,
            user: user,
            provider: unquote(provider),
            needs_reauth: true
          )

        over_threshold(user, integration, consecutive_hard_failures: 200)

        assert :ok = AutoPause.run()

        assert %{is_active: true, paused_by_system_at: nil} = Repo.reload!(integration)
        assert all_enqueued(worker: EmailWorker) == []
      end
    end

    test "not one read live whose probe passes while its syncs fail", %{user: user} do
      integration = insert(:calendar_integration, user: user, provider: "caldav")

      over_threshold(user, integration,
        failures: 0,
        consecutive_hard_failures: 0,
        consecutive_sync_failures: 50,
        last_error_class: nil
      )

      assert :ok = AutoPause.run()
      assert %{is_active: true, paused_by_system_at: nil} = Repo.reload!(integration)
    end

    test "not one the booking page reads, though its first calendar fails the probe", ctx do
      integration = two_calendars(ctx.user)
      serve(fn "/cal/work/" -> nil end)
      over_threshold(ctx.user, integration)

      assert :ok = AutoPause.run()

      assert Repo.reload!(integration).paused_by_system_at == nil
      assert all_enqueued(worker: EmailWorker) == []
    end

    test "one whose blocking calendar the booking page cannot read", ctx do
      integration = two_calendars(ctx.user)
      serve(fn "/cal/work/" -> 500 end)
      over_threshold(ctx.user, integration)

      assert :ok = AutoPause.run()
      assert %{paused_by_system_at: %DateTime{}} = Repo.reload!(integration)
    end

    test "not one its owner switched off and on while the run was reading it", ctx do
      integration = two_calendars(ctx.user)

      serve(fn "/cal/work/" ->
        if Repo.reload!(integration).updated_at == integration.updated_at do
          for _off_then_on <- 1..2,
              do: {:ok, _toggled} = OwnerActions.toggle_integration(ctx.user.id, integration.id)
        end

        500
      end)

      over_threshold(ctx.user, integration)

      assert :ok = AutoPause.run()

      assert %{is_active: true, paused_by_system_at: nil} = Repo.reload!(integration)
      assert all_enqueued(worker: EmailWorker) == []
    end

    test "not one written since the run last read it", %{user: user} do
      integration = insert(:calendar_integration, user: user, provider: "caldav")
      read_before = %{integration | updated_at: DateTime.add(integration.updated_at, -1, :second)}

      assert {:error, :changed} = Management.pause_integration(read_before)
      assert Repo.reload!(integration).paused_by_system_at == nil
    end

    test "a feed whose syncs alone fail", %{user: user} do
      integration = insert(:calendar_integration, user: user, provider: "ics_url")

      over_threshold(user, integration,
        failures: 0,
        consecutive_hard_failures: 0,
        consecutive_sync_failures: 50,
        last_error_class: nil
      )

      assert :ok = AutoPause.run()
      assert %{paused_by_system_at: %DateTime{}} = Repo.reload!(integration)
    end

    test "not one the owner switched off, or paused before the mark existed", %{user: user} do
      integration =
        insert(:calendar_integration, user: user, provider: "caldav", is_active: false)

      over_threshold(user, integration)

      assert :ok = AutoPause.run()
      assert %{is_active: false, paused_by_system_at: nil} = Repo.reload!(integration)

      assert {:ok, %{paused_by_system_at: nil}} = Management.pause_integration(integration)
    end
  end

  test "flagged CalDAV, Exchange and feed calendars are no longer probed, Google and Outlook are",
       %{user: user} do
    [caldav, exchange, feed, google, outlook] =
      for provider <- ~w(caldav exchange ics_url google outlook) do
        integration =
          insert(:calendar_integration, user: user, provider: provider, needs_reauth: true)

        over_threshold(user, integration, last_check_at: nil)
        integration.id
      end

    due = :calendar |> IntegrationHealthStateQueries.due(DateTime.utc_now()) |> Enum.map(& &1.id)

    assert google in due
    assert outlook in due
    for id <- [caldav, exchange, feed], do: refute(id in due)
  end

  describe "a paused calendar that is read live" do
    test "leaves the page without times until it is switched off", ctx do
      paused =
        pause(
          ctx.user,
          insert(:calendar_integration, user: ctx.user, provider: "caldav", name: "Work")
        )

      assert {:error, reason} = offer(ctx.profile, ctx.date)

      assert Errors.classify_availability_error(reason, ctx.user.id) ==
               :host_calendar_disconnected

      assert Calendar.booking_page_health(ctx.user.id) == {:credentials_refused, ["Work"]}

      assert {:ok, %{is_active: false, paused_by_system_at: nil}} =
               OwnerActions.toggle_integration(ctx.user.id, paused.id)

      assert {:ok, [_first | _rest]} = offer(ctx.profile, ctx.date)
      assert Calendar.booking_page_health(ctx.user.id) == :no_calendar
    end

    test "closes it without a read of the calendars still running", ctx do
      insert(:calendar_integration,
        user: ctx.user,
        provider: "caldav",
        base_url: "https://dav.example.com",
        calendar_paths: ["/cal/running/"],
        calendar_list: [%{id: "/cal/running/", path: "/cal/running/", selected: true}]
      )

      test_pid = self()

      serve(fn path ->
        send(test_pid, {:read, path})
        nil
      end)

      read = fn ->
        EventFetcher.get_events_for_range_fresh(ctx.user.id, ctx.date, Date.add(ctx.date, 1))
      end

      assert {:ok, []} = read.()
      assert_received {:read, "/cal/running/"}

      insert(:calendar_integration,
        user: ctx.user,
        provider: "caldav",
        paused_by_system_at: DateTime.utc_now(:second)
      )

      assert {:error, :some_calendars_unavailable} = read.()
      refute_received {:read, _path}
    end

    test "frees the times when it is deleted", ctx do
      paused = pause(ctx.user, insert(:calendar_integration, user: ctx.user, provider: "caldav"))

      assert {:ok, _deleted} = OwnerActions.delete_integration(ctx.user.id, paused.id)
      assert {:ok, [_first | _rest]} = offer(ctx.profile, ctx.date)
    end

    test "closes nothing when none of its calendars blocks", ctx do
      pause(
        ctx.user,
        insert(:calendar_integration,
          user: ctx.user,
          provider: "caldav",
          calendar_list: [%{id: "a", path: "a", selected: true, blocks_availability: false}]
        )
      )

      assert {:ok, [_first | _rest]} = offer(ctx.profile, ctx.date)
      assert Calendar.booking_page_health(ctx.user.id) == :taking_bookings
    end
  end

  describe "a paused calendar that is read from the cache" do
    for provider <- ~w(ics_url exchange) do
      test "#{provider} still blocks after the nightly prune, until it is switched off", ctx do
        integration = insert(:calendar_integration, user: ctx.user, provider: unquote(provider))
        event = cache_event(integration, ctx.date)
        paused = pause(ctx.user, integration)

        assert :ok = perform_job(CalendarCachePruneWorker, %{})

        assert {:ok, slots} = offer(ctx.profile, ctx.date)
        assert "1:00 PM" in slots
        refute "2:00 PM" in slots

        window = [DateTime.add(event.start_at, -1, :hour), DateTime.add(event.start_at, 2, :hour)]
        assert [{busy_from, _to}] = apply(FreeBusy, :busy_intervals, [ctx.profile | window])
        assert DateTime.compare(busy_from, event.start_at) == :eq

        assert {:ok, %{is_active: false}} =
                 OwnerActions.toggle_integration(ctx.user.id, paused.id)

        assert {:ok, slots} = offer(ctx.profile, ctx.date)
        assert "2:00 PM" in slots
        assert FreeBusy.busy_intervals(ctx.profile, hd(window), List.last(window)) == []
      end
    end

    test "does not report a closed page", %{user: user} do
      pause(user, insert(:calendar_integration, user: user, provider: "exchange"))
      assert Calendar.booking_page_health(user.id) == :taking_bookings
    end
  end

  describe "background work on a paused calendar" do
    test "stops the sweep, the probe, the push channels and a second pause", %{user: user} do
      expired = DateTime.add(DateTime.utc_now(:second), -1, :hour)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          google_channel_id: "channel",
          google_channel_expires_at: expired
        )

      swept? = fn ->
        integration.id in Enum.map(CalendarIntegrationQueries.list_active_page(0, 500), & &1.id)
      end

      renewed? = fn ->
        integration.id in Enum.map(
          CalendarIntegrationWebhookQueries.list_expiring_google_channels(48),
          & &1.id
        )
      end

      due? = fn ->
        now = DateTime.add(DateTime.utc_now(), 2, :hour)
        integration.id in Enum.map(IntegrationHealthStateQueries.due(:calendar, now), & &1.id)
      end

      over_threshold(user, integration)
      assert swept?.() and renewed?.() and due?.()

      assert :ok = AutoPause.run()
      %{paused_by_system_at: %DateTime{} = marked_at} = Repo.reload!(integration)
      refute swept?.() or renewed?.() or due?.()

      assert :ok = AutoPause.run()
      assert Repo.reload!(integration).paused_by_system_at == marked_at
      assert [_only] = all_enqueued(worker: EmailWorker)

      # A probe queued before the pause learns nothing.
      before = Repo.get_by!(IntegrationHealthStateSchema, integration_id: integration.id)
      assert :ok = HealthCheck.perform_single_check(:calendar, integration.id)
      assert Repo.reload!(before) == before
    end
  end

  describe "bookings while a calendar is paused" do
    test "go to another calendar, and it cannot be made the primary", %{user: user} do
      integration =
        insert(:calendar_integration,
          user: user,
          provider: "exchange",
          default_booking_calendar_id: "a"
        )

      other = insert(:calendar_integration, user: user, provider: "caldav")
      {:ok, _primary} = Primary.set_primary_calendar_integration(user.id, integration.id)

      paused = pause(user, integration)

      assert primary_id(user) == other.id

      assert %{id: id} = BookingIntegrationResolver.resolve({paused.id, user.id})
      assert id == other.id

      assert {:error, :inactive} =
               Primary.set_primary_calendar_integration(user.id, paused.id)
    end

    test "have nowhere to go when it was the only one", %{user: user} do
      paused =
        pause(
          user,
          insert(:calendar_integration,
            user: user,
            provider: "exchange",
            default_booking_calendar_id: "a"
          )
        )

      assert BookingIntegrationResolver.resolve({paused.id, user.id}) == nil
      assert BookingIntegrationResolver.resolve(user.id) == nil
    end
  end

  describe "ending the pause" do
    test "new credentials clear the mark and give the primary role back", %{user: user} do
      integration = insert(:calendar_integration, user: user, provider: "caldav")
      {:ok, _primary} = Primary.set_primary_calendar_integration(user.id, integration.id)
      paused = pause(user, integration)
      assert primary_id(user) == nil

      assert {:ok, %{paused_by_system_at: nil}} = reconnect(paused)

      assert %{is_active: true, paused_by_system_at: nil} = Repo.reload!(integration)
      assert primary_id(user) == integration.id
      assert Calendar.booking_page_health(user.id) == :taking_bookings

      # The unhealthy streak is over too, so tonight's run leaves it alone.
      assert :ok = AutoPause.run()
      assert Repo.reload!(integration).paused_by_system_at == nil
    end

    test "an OAuth reconnect clears the mark and gives the primary role back", %{user: user} do
      integration = insert(:calendar_integration, user: user, provider: "google")
      {:ok, _primary} = Primary.set_primary_calendar_integration(user.id, integration.id)
      paused = pause(user, integration)

      assert {:ok, %{paused_by_system_at: nil}} =
               Management.reconnect_integration(paused, %{access_token: "new", is_active: true})

      assert primary_id(user) == integration.id
    end

    test "switching it off and on resumes it", %{user: user} do
      integration = insert(:calendar_integration, user: user, provider: "caldav")
      paused = pause(user, integration)

      {:ok, _off} = OwnerActions.toggle_integration(user.id, paused.id)

      assert {:ok, %{is_active: true, paused_by_system_at: nil}} =
               OwnerActions.toggle_integration(user.id, paused.id)

      assert primary_id(user) == integration.id
      assert :ok = AutoPause.run()
      assert Repo.reload!(integration).paused_by_system_at == nil
    end

    test "a background token refresh does not", %{user: user} do
      paused = pause(user, insert(:calendar_integration, user: user, provider: "google"))

      {:ok, _refreshed} = CalendarIntegrationQueries.update(paused, %{access_token: "fresh"})

      assert %{paused_by_system_at: %DateTime{}} = Repo.reload!(paused)
    end
  end

  test "an organiser whose page a paused calendar closes is not counted as a refusal to explain",
       %{user: user} do
    now = DateTime.utc_now()
    feed_owner = insert(:user)
    pause(user, insert(:calendar_integration, user: user, provider: "caldav"))
    pause(feed_owner, insert(:calendar_integration, user: feed_owner, provider: "ics_url"))

    assert CalendarIntegrationQueries.user_ids_flagged_for_reauth([user.id, feed_owner.id], now) ==
             MapSet.new([user.id])
  end
end
