defmodule TymeslotWeb.Dashboard.CalendarSettings.SyncErrorNoticeTest do
  @moduledoc """
  A calendar connection whose syncs keep failing tells its owner why on its
  card, and stops saying so once a sync succeeds.

  Driven end to end: the real sync worker fails against a stubbed server,
  the integrations page shows the stored reason, and the next successful
  sync clears it. CalDAV and Exchange store their reasons through different
  workers, so each is covered.
  """

  # The failure threshold and the HTTP client are application config.
  use TymeslotWeb.LiveCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :live
  @moduletag :calendar
  @moduletag :integrations

  import Mox, only: [stub: 3]
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.ExchangeSyncStubs
  import Tymeslot.Factory

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.ExchangeCase
  alias Tymeslot.FreeBusy
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Integrations.Calendar.Outlook.LastReads
  alias Tymeslot.Integrations.Calendar.ReadRefusal
  alias Tymeslot.Integrations.Calendar.ReadRefusal.Reads
  alias Tymeslot.Integrations.HealthCheck
  alias Tymeslot.Integrations.HealthCheck.Monitor
  alias Tymeslot.Profiles
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  @exchange_url "https://mail.example.com/EWS/Exchange.asmx"

  setup :setup_dashboard_user

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    # One failed cycle is enough to make the connection unhealthy here.
    with_scoped_config(:tymeslot, :sync_failure_unhealthy_threshold, 1)
    :ok
  end

  test "a CalDAV calendar whose sync is refused says so until a sync succeeds", %{
    conn: conn,
    user: user
  } do
    integration =
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        name: "Team CalDAV",
        is_active: true,
        base_url: "http://localhost:65432",
        username_encrypted: Encryption.encrypt("alice"),
        password_encrypted: Encryption.encrypt("s3cret"),
        calendar_paths: [path1()],
        caldav_sync_tier: 3
      )

    ReqTest.stub(:tymeslot_http, fn conn -> Conn.send_resp(conn, 418, "") end)
    assert {:discard, _reason} = sync_caldav(integration)

    assert notices(conn) == ["The calendar server refused the request."]

    ReqTest.stub(:tymeslot_http, fn conn ->
      conn
      |> Conn.put_resp_header("content-type", "application/xml")
      |> Conn.send_resp(207, caldav_report_xml("#{path1()}event1.ics", ical_path1()))
    end)

    assert :ok = sync_caldav(integration)

    assert notices(conn) == []
  end

  # Reconnecting would not help: the host has to know which calendar it is.
  test "a CalDAV connection names the shared calendar that refuses it, until it is shared again",
       %{conn: conn, user: user} do
    integration =
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        name: "Team CalDAV",
        is_active: true,
        calendar_paths: [path1(), path2()],
        default_booking_calendar_id: path1(),
        calendar_list: [
          %CalendarEntry{id: path1(), path: path1(), name: "Work", selected: true},
          %CalendarEntry{id: path2(), path: path2(), name: "Anna's shifts", selected: true}
        ],
        caldav_sync_tier: 3
      )

    ReqTest.stub(:tymeslot_http, fn conn ->
      if conn.request_path == path2(),
        do: Conn.send_resp(conn, 403, ""),
        else: respond_to_dual_paths(conn)
    end)

    assert :ok = sync_caldav(integration)

    assert notices(conn) == [
             "The calendar server refused access to the calendar “Anna's shifts”, so your booking page offers no times. Ask its owner to share it with you again or, to offer times without it, set it to “Show only” or “Off”."
           ]

    ReqTest.stub(:tymeslot_http, &respond_to_dual_paths/1)
    assert :ok = sync_caldav(integration)

    assert notices(conn) == []
  end

  test "an Exchange calendar whose server fails says so until a sync succeeds", %{
    conn: conn,
    user: user
  } do
    ExchangeCase.reset_breaker(@exchange_url)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "exchange",
        name: "Work Exchange",
        is_active: true,
        base_url: @exchange_url,
        username_encrypted: Encryption.encrypt("user@example.com"),
        password_encrypted: Encryption.encrypt("secret"),
        provider_account_email: "user@example.com",
        calendar_list: []
      )

    ReqTest.stub(:tymeslot_http, fn conn -> Conn.resp(conn, 503, "") end)

    assert {:discard, _reason} = run(integration)

    assert notices(conn) == [
             "The calendar server reported an error. Tymeslot will retry automatically."
           ]

    stub_full_sync()
    assert :ok = run(integration)

    assert notices(conn) == []
  end

  # A host with several mailboxes added must be told which one to fix.
  test "an Exchange calendar names the mailbox that refused its read, until a sync reads it", %{
    conn: conn,
    user: user
  } do
    ExchangeCase.reset_breaker(@exchange_url)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "exchange",
        name: "Work Exchange",
        is_active: true,
        base_url: @exchange_url,
        username_encrypted: Encryption.encrypt("user@example.com"),
        password_encrypted: Encryption.encrypt("secret"),
        provider_account_email: "user@example.com",
        delegated_mailboxes: ["alex@example.com", "sam@example.com"],
        calendar_list: [
          delegated_calendar("alex-cal", "alex@example.com"),
          delegated_calendar("sam-cal", "sam@example.com")
        ]
      )

    stub_full_sync(
      intervals: %{
        "user@example.com" => [default_interval()],
        "alex@example.com" => [],
        "sam@example.com" => {:refused, "ErrorNoFreeBusyAccess"}
      }
    )

    assert :ok = run(integration)

    assert notices(conn) == [
             "Tymeslot could not read the calendar of sam@example.com: ask its owner to share it with you, or remove it."
           ]

    stub_full_sync(
      intervals: %{
        "user@example.com" => [default_interval()],
        "alex@example.com" => [],
        "sam@example.com" => []
      }
    )

    assert :ok = run(integration)

    assert notices(conn) == []
  end

  # Nothing about the connection fails, so only the feed that goes without the
  # calendar can say so.
  test "an Outlook calendar the free/busy feed goes without is named until it is read again", %{
    conn: conn,
    user: user
  } do
    {:ok, profile} = user.id |> Profiles.get_profile() |> FreeBusy.enable_feed()

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        is_active: true,
        calendar_list: [
          %CalendarEntry{id: "main", name: "Calendar", primary: true, selected: true},
          %CalendarEntry{id: "pat", name: "Calendar", owner_name: "Pat", selected: true}
        ]
      )

    stub(OutlookCalendarAPIMock, :list_events, fn _integration, "pat", _from, _to ->
      {:error, :forbidden, "Access is denied."}
    end)

    assert notices(conn) == []
    assert conn |> get(~p"/free-busy/#{profile.freebusy_token}") |> response(200)

    assert [notice] = notices(conn)
    assert notice =~ "Tymeslot cannot read the calendar “Calendar (Pat)”."
    assert notice =~ "your free/busy feed leaves this calendar's times out"

    LastReads.forget(integration.id)

    stub(OutlookCalendarAPIMock, :list_events, fn _integration, "pat", _from, _to -> {:ok, []} end)

    assert conn |> get(~p"/free-busy/#{profile.freebusy_token}") |> response(200)

    assert notices(conn) == []
  end

  # A Google or Outlook sync stores no notice of its own, and the email about the
  # calendar and the dashboard's banner both send the host to its card.
  for provider <- ["google", "outlook"] do
    test "a #{provider} calendar its provider refuses is named until it is shown only", %{
      conn: conn,
      user: user
    } do
      integration = refused_calendar(user, unquote(provider))

      assert notices(conn) == [
               "The calendar server refused access to the calendar “Calendar (Pat)”, so your booking page offers no times. Ask its owner to share it with you again or, to offer times without it, set it to “Show only” or “Off”."
             ]

      {:ok, _shown} = Calendar.set_calendar_state(user.id, integration.id, "pat", :show)

      assert notices(conn) == []
    end
  end

  test "a refused Outlook calendar the free/busy feed goes without too is named once", %{
    conn: conn,
    user: user
  } do
    integration = refused_calendar(user, "outlook")
    CalendarFeed.mark_left_out(integration, "pat")

    assert [notice] = notices(conn)
    assert notice =~ "Tymeslot cannot read the calendar “Calendar (Pat)”."
    refute notice =~ "Bookings go into"
  end

  # It can be set to neither “Show only” nor “Off” while they do.
  for left_out? <- [false, true] do
    test "a refused calendar bookings go into says to move them (left out: #{left_out?})", %{
      conn: conn,
      user: user
    } do
      integration = refused_calendar(user, "outlook", default_booking_calendar_id: "pat")
      if unquote(left_out?), do: CalendarFeed.mark_left_out(integration, "pat")

      assert [notice] = notices(conn)

      assert notice =~
               "set it to “Show only” or “Off”. Bookings go into “Calendar (Pat)”. Before you can set it to “Show only” or “Off”, choose another calendar for them."
    end
  end

  test "a reconnected calendar drops the reason it was flagged for", %{conn: conn, user: user} do
    integration =
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        is_active: true,
        needs_reauth: true,
        sync_error:
          "The calendar server rejected the stored credentials. Please reconnect the calendar."
      )

    assert {:ok, reconnected} =
             Management.update_calendar_integration(integration, %{
               username: "alice",
               password: "new-password"
             })

    # A later failure that records no reason of its own, such as a refused
    # bulk deletion, still turns the card unhealthy.
    HealthCheck.record_sync_failure(:calendar, reconnected)

    assert HealthCheck.attention_status(reconnected, health_state(:calendar, reconnected)) ==
             :unhealthy

    assert notices(conn) == []
  end

  # Video cards show only a reconnection reason: a video integration's
  # `sync_error` is not written for every failure, so an unhealthy one keeps
  # it to itself, as before calendar cards began showing theirs.
  test "a failing video connection still shows no stored sync error", %{conn: conn, user: user} do
    video =
      insert(:video_integration,
        user: user,
        provider: "google_meet",
        is_active: true,
        needs_reauth: false,
        sync_error: "Timed out talking to the server."
      )

    HealthCheck.record_sync_failure(:video, video)
    assert HealthCheck.attention_status(video, health_state(:video, video)) == :unhealthy

    {:ok, _view, html} = live(conn, ~p"/dashboard/integrations?tab=video")

    refute html =~ "Timed out talking to the server."
  end

  defp delegated_calendar(id, owner_address) do
    %CalendarEntry{
      id: id,
      name: "Calendar",
      owner_address: owner_address,
      selected: true,
      blocks_availability: true
    }
  end

  defp health_state(type, integration),
    do: Monitor.get_state(type, integration.id, integration.user_id)

  defp sync_caldav(integration),
    do: perform_job(SyncCalDavCalendarWorker, %{"calendar_integration_id" => integration.id})

  # The card notices on a fresh visit to the page; the user has one calendar.
  # What a sync that was refused Pat's calendar leaves behind.
  defp refused_calendar(user, provider, attrs \\ []) do
    integration =
      insert(
        :calendar_integration,
        [
          user: user,
          provider: provider,
          is_active: true,
          calendar_list: [
            %CalendarEntry{id: "main", name: "Calendar", primary: true, selected: true},
            %CalendarEntry{id: "pat", name: "Calendar", owner_name: "Pat", selected: true}
          ]
        ] ++ attrs
      )

    :ok = ReadRefusal.settle(integration, %Reads{refused: ["pat"], unanswered: []})
    integration
  end

  defp notices(conn) do
    {:ok, _view, html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("[data-part='notice']")
    |> Enum.map(&String.trim(LazyHTML.text(&1)))
  end
end
