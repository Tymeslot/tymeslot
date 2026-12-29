defmodule TymeslotWeb.Dashboard.CalendarSettings.ReconnectHttpTest do
  @moduledoc """
  End-to-end tests for the CalDAV reconnect flow that exercise a real HTTP
  round-trip. The transport is stubbed with `Req.Test`, the project-wide
  convention for HTTP fakes, so the test drives the LiveView through the
  modal, the form submit, and the full CalDAV discovery pipeline down to the
  `HTTPClient → Req → Req.Test` boundary.
  """

  use TymeslotWeb.LiveCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :live
  @moduletag :integrations
  @moduletag :calendar

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Phoenix.Component
  alias Phoenix.LiveView.Socket
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CircuitBreaker, as: CalendarCircuitBreaker
  alias Tymeslot.Integrations.Shared.ProviderBreakers
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.CalDAVDiscoveryStub
  alias Tymeslot.Workers.SyncCalDavCalendarWorker
  alias TymeslotWeb.Components.Dashboard.Integrations.Calendar.CaldavReconnectModal

  # Route CalDAV HTTP through the real HTTPClient so `Req.Test` can intercept
  # and assert on each request/response. The global test config wires
  # :http_client_module to a Mox mock by default.

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    # The test server runs on localhost — allow the SSRF guard to pass for this
    # trusted in-process test while keeping the production default (false).
    with_scoped_config(:tymeslot, :allow_private_ips_for_calendar, true)

    # A previous test may have tripped the breaker; reset both the named
    # breaker and the host-specific one so a prior 401 run doesn't
    # short-circuit the next run's PROPFIND.
    CalendarCircuitBreaker.reset(:caldav)

    CalendarCircuitBreaker.reset(
      :caldav,
      ProviderBreakers.host_from_base_url("http://localhost:65432")
    )

    :ok
  end

  setup :setup_dashboard_user

  describe "CalDAV reconnect submit (same-account, live HTTP)" do
    setup %{user: user} do
      # Port 65432 is unused on the CI host; Req.Test intercepts the request
      # at the transport plug so no actual socket is opened.
      base_url = "http://localhost:65432"

      integration =
        insert(:calendar_integration,
          user: user,
          name: "Bypass CalDAV",
          provider: "caldav",
          base_url: base_url,
          username_encrypted: Encryption.encrypt("alice"),
          password_encrypted: Encryption.encrypt("oldpass"),
          calendar_paths: ["/calendars/alice/default/"],
          provider_account_id: "#{base_url}||alice",
          is_active: true,
          needs_reauth: true
        )

      %{integration: integration, base_url: base_url}
    end

    test "valid new password: advances to picker, existing calendar pre-ticked, save persists",
         %{conn: conn, integration: integration} do
      # Unified reconnect: even with unchanged URL + username we always run
      # discovery so the user can review and adjust calendar selections.
      # Existing selections must come back pre-ticked so a pure password
      # rotation only needs one extra click.
      stub_caldav_discovery_server(
        accept: "alice:newpass",
        principal_path: "/principals/alice/",
        home_set_path: "/calendars/alice/",
        calendar_href: "/calendars/alice/default/",
        calendar_name: "Default"
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      # A needs_reauth integration surfaces its Reconnect control on the
      # collapsed header, so click it without expanding the row.
      view
      |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
      |> render_click()

      html = check_credentials(view, integration, "alice", "newpass")

      # Modal must have advanced to the calendar-selection phase with the
      # existing calendar pre-ticked.
      assert has_element?(view, "form[phx-submit='reconnect_caldav_submit']")
      assert html =~ "Default"

      assert has_element?(
               view,
               "input[type=checkbox][checked][value='/calendars/alice/default/']"
             )

      # Submitting the (pre-ticked) selection persists the new password.
      view
      |> form("form[phx-submit='reconnect_caldav_submit']", %{
        "selected_paths" => ["/calendars/alice/default/"]
      })
      |> render_submit()

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.needs_reauth == false
      assert Encryption.decrypt(reloaded.password_encrypted) == "newpass"
      assert reloaded.calendar_paths == ["/calendars/alice/default/"]
    end

    test "a calendar whose stored credentials cannot be read opens with them empty and is repaired",
         %{conn: conn, integration: integration} do
      integration
      |> Changeset.change(
        username_encrypted: :crypto.strong_rand_bytes(40),
        password_encrypted: :crypto.strong_rand_bytes(40)
      )
      |> Repo.update!()

      stub_caldav_discovery_server(
        accept: "alice:newpass",
        principal_path: "/principals/alice/",
        home_set_path: "/calendars/alice/",
        calendar_href: "/calendars/alice/default/",
        calendar_name: "Default"
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")
      open_reconnect(view, integration)

      assert has_element?(view, "input[name='reconnect[url]'][value='#{integration.base_url}']")
      assert has_element?(view, "input[name='reconnect[username]']")
      refute has_element?(view, "input[name='reconnect[username]'][value]:not([value=''])")

      check_credentials(view, integration, "alice", "newpass")

      view
      |> form("form[phx-submit='reconnect_caldav_submit']", %{
        "selected_paths" => ["/calendars/alice/default/"]
      })
      |> render_submit()

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      refute reloaded.needs_reauth
      assert Encryption.decrypt(reloaded.username_encrypted) == "alice"
      assert Encryption.decrypt(reloaded.password_encrypted) == "newpass"
    end

    test "user can tick a previously-unselected calendar to add it",
         %{conn: conn, integration: integration} do
      # Bug fix coverage: discovery returns both the already-synced calendar
      # and a previously-unselected "Work" calendar. The user ticks the new
      # one and saves — both paths must end up in `calendar_paths` without
      # having to delete and recreate the integration.
      stub_two_calendar_discovery_server(
        accept: "alice:oldpass",
        principal_path: "/principals/alice/",
        home_set_path: "/calendars/alice/",
        calendars: [
          {"/calendars/alice/default/", "Default"},
          {"/calendars/alice/work/", "Work"}
        ]
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      # A needs_reauth integration surfaces its Reconnect control on the
      # collapsed header, so click it without expanding the row.
      view
      |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
      |> render_click()

      check_credentials(view, integration, "alice", "oldpass")

      # The previously-unselected calendar is visible and unticked; the
      # already-synced one is ticked.
      assert has_element?(
               view,
               "input[type=checkbox][checked][value='/calendars/alice/default/']"
             )

      refute has_element?(
               view,
               "input[type=checkbox][checked][value='/calendars/alice/work/']"
             )

      # User ticks the new calendar and saves.
      view
      |> form("form[phx-submit='reconnect_caldav_submit']", %{
        "selected_paths" => [
          "/calendars/alice/default/",
          "/calendars/alice/work/"
        ]
      })
      |> render_submit()

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)

      assert Enum.sort(reloaded.calendar_paths) ==
               Enum.sort(["/calendars/alice/default/", "/calendars/alice/work/"])
    end

    test "invalid password: error shown on credentials phase, record unchanged", %{
      conn: conn,
      integration: integration
    } do
      # All requests return 401 — discovery surfaces an auth-style error
      # which Reconnection translates into {:error, :invalid_credentials}.
      # The modal must stay on the credentials phase.
      ReqTest.stub(:tymeslot_http, fn conn -> Conn.resp(conn, 401, "") end)

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      # A needs_reauth integration surfaces its Reconnect control on the
      # collapsed header, so click it without expanding the row.
      view
      |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
      |> render_click()

      html = check_credentials(view, integration, "alice", "bogus")

      assert html =~ "Could not sign in with those credentials"
      refute has_element?(view, "form[phx-submit='reconnect_caldav_submit']")

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.needs_reauth == true
      assert Encryption.decrypt(reloaded.password_encrypted) == "oldpass"
    end

    # A server behind the owner's VPN times out from Tymeslot; the modal says
    # so rather than asking them to try again.
    test "a server that does not answer: the address field names the network it may sit on", %{
      conn: conn,
      integration: integration
    } do
      ReqTest.stub(:tymeslot_http, &ReqTest.transport_error(&1, :timeout))

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
      |> render_click()

      check_credentials(view, integration, "alice", "newpass")

      assert has_element?(view, "#reconnect_url[aria-invalid='true']")

      assert has_element?(
               view,
               "#reconnect_url-error",
               "only reachable from your organisation's network or over a VPN"
             )

      refute has_element?(view, "#caldav-reconnect-credentials-form .brand-card")
      assert_push_event(view, "focus", %{id: "reconnect_url"})
    end

    # It answered, so its address is right.
    for status <- [500, 503] do
      test "a server answering #{status}: reported under the form, not as a wrong address", %{
        conn: conn,
        integration: integration
      } do
        ReqTest.stub(:tymeslot_http, &Conn.resp(&1, unquote(status), ""))

        {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")
        open_reconnect(view, integration)
        check_credentials(view, integration, "alice", "newpass")

        assert has_element?(
                 view,
                 "#caldav-reconnect-credentials-form .brand-card p.text-red-600",
                 "The calendar service encountered an error. Please try again later."
               )

        refute has_element?(view, "#reconnect_url[aria-invalid='true']")
        refute_push_event(view, "focus", %{id: "reconnect_url"})
      end
    end

    # Its address is fixed, so there is no field to correct.
    test "an iCloud server that cannot be reached is reported under the form", %{
      conn: conn,
      user: user
    } do
      integration =
        insert(:calendar_integration,
          user: user,
          name: "My iCloud",
          provider: "apple",
          base_url: "https://caldav.icloud.com",
          username_encrypted: Encryption.encrypt("alice@icloud.com"),
          password_encrypted: Encryption.encrypt("oldpass"),
          calendar_paths: ["/123/calendars/home/"],
          provider_account_id: "https://caldav.icloud.com||alice@icloud.com",
          is_active: true,
          needs_reauth: true
        )

      ReqTest.stub(:tymeslot_http, &ReqTest.transport_error(&1, :timeout))

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")
      open_reconnect(view, integration)

      view
      |> form("#caldav-reconnect-credentials-form",
        reconnect: %{username: "alice@icloud.com", password: "newpass"}
      )
      |> render_submit()

      render_async(view, 5_000)

      assert has_element?(view, "#caldav-reconnect-credentials-form .brand-card p.text-red-600")
      refute has_element?(view, "#caldav-reconnect-credentials-form [aria-invalid='true']")
      refute_push_event(view, "focus", %{id: "reconnect_url"})
    end
  end

  describe "a server that hangs" do
    setup %{user: user} do
      insert_caldav = fn name, username ->
        insert(:calendar_integration,
          user: user,
          name: name,
          provider: "caldav",
          base_url: "http://localhost:65432",
          username_encrypted: Encryption.encrypt(username),
          password_encrypted: Encryption.encrypt("oldpass"),
          calendar_paths: ["/calendars/#{username}/default/"],
          provider_account_id: "http://localhost:65432||#{username}",
          is_active: true
        )
      end

      test_pid = self()

      # Holds each check until the test answers it.
      ReqTest.stub(:tymeslot_http, fn conn ->
        send(test_pid, {:checking, self()})
        receive do: (:answer -> Conn.resp(conn, 401, ""))
      end)

      %{hanging: insert_caldav.("Hanging", "alice"), other: insert_caldav.("Other", "bob")}
    end

    test "leaves the page responsive and keeps what was typed for the answer", %{
      conn: conn,
      hanging: hanging
    } do
      view = submit_and_hang(conn, hanging)

      assert has_element?(view, "#caldav-reconnect-credentials-form button[disabled]")
      assert has_element?(view, "#reconnect_password[value='newpass']")

      assert_receive {:checking, task}
      answer_until_done(task)
      render_async(view, 5_000)

      assert has_element?(
               view,
               "#caldav-reconnect-credentials-form",
               "Could not sign in with those credentials"
             )

      refute has_element?(view, "#caldav-reconnect-credentials-form button[disabled]")
      assert has_element?(view, "#reconnect_password[value='newpass']")
    end

    test "closing the dialog stops the check", %{conn: conn, hanging: hanging} do
      view = submit_and_hang(conn, hanging)
      assert_receive {:checking, task}
      ref = Process.monitor(task)

      render_click(with_target(view, "#caldav-reconnect-modal"), "close_reconnect_modal")

      assert_receive {:DOWN, ^ref, :process, ^task, _reason}
      refute has_element?(view, "#caldav-reconnect-credentials-form")
    end

    test "opening the dialog for another calendar stops the check", %{
      conn: conn,
      hanging: hanging,
      other: other
    } do
      view = submit_and_hang(conn, hanging)
      assert_receive {:checking, task}
      ref = Process.monitor(task)

      open_reconnect(view, other)

      assert_receive {:DOWN, ^ref, :process, ^task, _reason}
      assert has_element?(view, "#caldav-reconnect-modal", "Reconnect Other")
      assert has_element?(view, "#reconnect_username[value='bob']")
      refute has_element?(view, "#caldav-reconnect-credentials-form button[disabled]")
    end

    test "a second check replaces the first", %{conn: conn, hanging: hanging} do
      view = submit_and_hang(conn, hanging)
      assert_receive {:checking, first}
      ref = Process.monitor(first)

      submit_credentials(view, hanging, "alice", "newerpass")

      assert_receive {:DOWN, ^ref, :process, ^first, _reason}
      assert_receive {:checking, second}
      assert second != first
      assert has_element?(view, "#reconnect_password[value='newerpass']")
    end

    # Everything the check calls turns a failure into an error of its own, so
    # a crash is handed to the dialog directly.
    @tag :capture_log
    test "a check that crashes says so and keeps what was typed" do
      {:ok, socket} = CaldavReconnectModal.mount(%Socket{})
      typed = %{"username" => "alice", "password" => "newpass"}
      socket = Component.assign(socket, is_submitting: true, form_values: typed)

      assert {:noreply, %{assigns: assigns}} =
               CaldavReconnectModal.handle_async(:check_credentials, {:exit, :boom}, socket)

      assert assigns.form_errors == %{generic: ["Something went wrong. Please try again."]}
      assert assigns.form_values == typed
      refute assigns.is_submitting
    end

    # Cancelling cannot take back an answer already on its way, so it is
    # delivered to the dialog as it stands by then.
    test "an answer that arrives once the dialog moved on is dropped" do
      {:ok, socket} = CaldavReconnectModal.mount(%Socket{})

      late =
        {:ok,
         {:ok, :needs_calendar_selection,
          %{calendars: [%{path: "/calendars/alice/", name: "Alice"}], credentials: %{}}}}

      assert {:noreply, ^socket} =
               CaldavReconnectModal.handle_async(:check_credentials, late, socket)
    end
  end

  describe "account change reconnect" do
    setup %{user: user} do
      base_url = "http://localhost:65432"

      integration =
        insert(:calendar_integration,
          user: user,
          name: "Account Change CalDAV",
          provider: "caldav",
          base_url: base_url,
          username_encrypted: Encryption.encrypt("alice"),
          password_encrypted: Encryption.encrypt("oldpass"),
          calendar_paths: ["/calendars/alice/default/"],
          provider_account_id: "#{base_url}||alice",
          is_active: true,
          needs_reauth: false
        )

      %{integration: integration, base_url: base_url}
    end

    test "zero-calendar guard: submitting selection with no ticks shows an error", %{
      conn: conn,
      integration: integration
    } do
      # Use bob:newpass so credentials_change_kind returns :account_change.
      # The stub confirms auth and returns an empty multistatus, which the
      # discovery parser treats as an empty calendar list. The LiveView
      # advances to :calendar_selection; submitting without any ticked paths
      # must stay on that phase and show the "select at least one" message.
      stub_caldav_server(accept: "bob:newpass")

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
      |> render_click()

      check_credentials(view, integration, "bob", "newpass")

      # Submit the calendar-selection form with no paths selected.
      html =
        view
        |> element("form[phx-submit='reconnect_caldav_submit']")
        |> render_submit(%{})

      assert html =~ "Please select at least one calendar"

      # Modal stays on the calendar-selection phase — the submit button and
      # "Select calendars" heading must still be visible.
      assert html =~ "Select calendars to sync"

      # The DB record must be untouched.
      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.calendar_paths == ["/calendars/alice/default/"]
      assert Encryption.decrypt(reloaded.username_encrypted) == "alice"
    end

    test "auth error during discovery stays on credentials phase", %{
      conn: conn,
      integration: integration
    } do
      # Every request returns 401 so the discovery step fails with
      # {:error, :invalid_credentials} and the modal must NOT advance
      # to the calendar-selection phase.
      ReqTest.stub(:tymeslot_http, fn conn -> Conn.resp(conn, 401, "") end)

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
      |> render_click()

      html = check_credentials(view, integration, "bob", "wrongpass")

      assert html =~ "Could not sign in with those credentials"

      # The credentials form must still be present; no calendar-selection UI.
      refute html =~ "Select calendars to sync"

      # DB record unchanged.
      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert Encryption.decrypt(reloaded.username_encrypted) == "alice"
    end

    test "URL change persists new credentials and calendar_paths", %{
      conn: conn,
      integration: integration
    } do
      new_calendar_href = "/calendars/bob/work/"
      new_calendar_name = "Bob Work"

      stub_caldav_discovery_server(
        accept: "bob:newpass",
        calendar_href: new_calendar_href,
        calendar_name: new_calendar_name
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
      |> render_click()

      # Phase 1: submit changed credentials (username flip triggers :account_change).
      check_credentials(view, integration, "bob", "newpass")

      # The LiveView must now be in the :calendar_selection phase with the
      # discovered calendar visible.
      assert has_element?(view, "form[phx-submit='reconnect_caldav_submit']")
      assert render(view) =~ new_calendar_name

      # Phase 2: tick the new calendar and submit.
      view
      |> form("form[phx-submit='reconnect_caldav_submit']", %{
        "selected_paths" => [new_calendar_href]
      })
      |> render_submit()

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert Encryption.decrypt(reloaded.username_encrypted) == "bob"
      assert Encryption.decrypt(reloaded.password_encrypted) == "newpass"
      assert reloaded.calendar_paths == [new_calendar_href]
      assert reloaded.needs_reauth == false

      # Modal must close: CaldavReconnectModal resets its `:show` flag.
      refute has_element?(view, "form[phx-submit='reconnect_caldav_submit']")
    end
  end

  describe "CalDAV badge lifecycle" do
    setup %{user: user} do
      base_url = "http://localhost:65432"

      integration =
        insert(:calendar_integration,
          user: user,
          name: "Lifecycle CalDAV",
          provider: "caldav",
          base_url: base_url,
          username_encrypted: Encryption.encrypt("alice"),
          password_encrypted: Encryption.encrypt("oldpass"),
          calendar_paths: ["/calendars/alice/default/"],
          provider_account_id: "#{base_url}||alice",
          is_active: true,
          needs_reauth: false
        )

      %{integration: integration, base_url: base_url}
    end

    test "sync 401 flips needs_reauth; reconnect clears it", %{
      conn: conn,
      integration: integration
    } do
      # Phase 1: every CalDAV request returns 401 — the worker's tier-detection
      # probe fails and `log_auth_error/1` flips `needs_reauth` to true.
      ReqTest.stub(:tymeslot_http, fn http_conn -> Conn.send_resp(http_conn, 401, "") end)

      assert {:discard, _reason} =
               perform_job(SyncCalDavCalendarWorker, %{
                 "calendar_integration_id" => integration.id
               })

      flagged = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert flagged.needs_reauth == true

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")
      # The needs-reauth warning badge (amber) shows on the collapsed row.
      assert has_element?(view, "span.text-amber-700", "Reconnect")

      # Phase 2: the server now accepts the rotated password and the user
      # reconnects through the modal. Unified reconnect always shows the
      # calendar picker, so submit credentials then confirm the existing
      # selection. The badge must disappear after the final save.
      stub_caldav_discovery_server(
        accept: "alice:newpass",
        principal_path: "/principals/alice/",
        home_set_path: "/calendars/alice/",
        calendar_href: "/calendars/alice/default/",
        calendar_name: "Default"
      )

      # The integration is flagged needs_reauth, so its Reconnect control sits
      # on the collapsed header — click it without expanding the row.
      view
      |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
      |> render_click()

      check_credentials(view, integration, "alice", "newpass")

      view
      |> form("form[phx-submit='reconnect_caldav_submit']", %{
        "selected_paths" => ["/calendars/alice/default/"]
      })
      |> render_submit()

      # The needs-reauth warning badge (the amber `span.text-amber-700`) is gone
      # once the credential is refreshed — needs_reauth is cleared, so neither
      # the badge nor the collapsed-header Reconnect control renders any more.
      refute has_element?(view, "span.text-amber-700", "Reconnect")

      reloaded = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert reloaded.needs_reauth == false
    end
  end

  defp open_reconnect(view, integration) do
    view
    |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
    |> render_click()
  end

  defp submit_credentials(view, integration, username, password) do
    view
    |> form("form[phx-submit='reconnect_caldav_discover']",
      reconnect: %{url: integration.base_url, username: username, password: password}
    )
    |> render_submit()
  end

  # Submits the credentials and waits for the server's answer.
  defp check_credentials(view, integration, username, password) do
    submit_credentials(view, integration, username, password)
    render_async(view, 5_000)
  end

  defp submit_and_hang(conn, integration) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")
    open_reconnect(view, integration)
    submit_credentials(view, integration, "alice", "newpass")
    view
  end

  # Discovery may send more than one request, each of which waits.
  defp answer_until_done(task) do
    ref = Process.monitor(task)
    send(task, :answer)
    answer_next(task, ref)
  end

  defp answer_next(task, ref) do
    receive do
      {:checking, ^task} ->
        send(task, :answer)
        answer_next(task, ref)

      {:DOWN, ^ref, :process, ^task, _reason} ->
        :ok
    after
      5_000 -> flunk("the check did not finish")
    end
  end

  # Serves any authenticated PROPFIND with an empty 207 multistatus and
  # rejects mismatched or missing Basic-auth headers with 401. The
  # password-only reconnect branch only needs the server to confirm
  # authentication succeeded; a bare multistatus response is enough for the
  # downstream discovery parser to return `{:ok, []}`.
  defp stub_caldav_server(accept: accept_basic) do
    ReqTest.stub(:tymeslot_http, fn http_conn ->
      case Conn.get_req_header(http_conn, "authorization") do
        ["Basic " <> encoded] ->
          case Base.decode64(encoded) do
            {:ok, ^accept_basic} ->
              http_conn
              |> Conn.put_resp_header("content-type", "application/xml")
              |> Conn.resp(
                207,
                ~s|<?xml version="1.0"?><multistatus xmlns="DAV:"/>|
              )

            _other ->
              Conn.resp(http_conn, 401, "")
          end

        _no_header ->
          Conn.resp(http_conn, 401, "")
      end
    end)
  end

  # Responds to authenticated PROPFINDs with a single-calendar 207, driving the
  # discovery parser to return one calendar entry. Used for the account-change
  # happy-path test where calendar selection must be exercised.
  defp stub_caldav_discovery_server(opts) do
    accept_basic = Keyword.fetch!(opts, :accept)
    principal_path = Keyword.get(opts, :principal_path, "/principals/bob/")
    home_set_path = Keyword.get(opts, :home_set_path, "/calendars/bob/")
    calendar_href = Keyword.fetch!(opts, :calendar_href)
    calendar_name = Keyword.fetch!(opts, :calendar_name)

    CalDAVDiscoveryStub.stub(accept_basic, principal_path, home_set_path, [
      {calendar_href, calendar_name}
    ])
  end

  # Variant that responds with multiple calendars — used to verify the user
  # can tick a previously-unselected calendar during reconnect.
  defp stub_two_calendar_discovery_server(opts) do
    accept_basic = Keyword.fetch!(opts, :accept)
    principal_path = Keyword.fetch!(opts, :principal_path)
    home_set_path = Keyword.fetch!(opts, :home_set_path)
    calendars = Keyword.fetch!(opts, :calendars)

    CalDAVDiscoveryStub.stub(accept_basic, principal_path, home_set_path, calendars)
  end
end
