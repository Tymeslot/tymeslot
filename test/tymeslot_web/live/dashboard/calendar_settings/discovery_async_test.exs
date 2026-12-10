defmodule TymeslotWeb.Dashboard.CalendarSettings.DiscoveryAsyncTest do
  @moduledoc """
  Discovering a CalDAV server's calendars from the dashboard's connect form
  runs off the LiveView's process: the form answers events while discovery
  waits on the server, the result is applied when it arrives, and leaving the
  form or submitting again stops the discovery still running.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :live
  @moduletag :calendar
  @moduletag :integrations

  import Mox
  import Phoenix.LiveViewTest
  import Tymeslot.DashboardTestHelpers

  alias Tymeslot.CalDAVTestHelpers

  @calendar_listing CalDAVTestHelpers.calendar_listing_xml("/calendars/user/", [
                      {"/calendars/user/work/", "Work", ["read", "write"]},
                      {"/calendars/user/personal/", "Personal", ["read", "write"]}
                    ])

  setup :verify_on_exit!
  setup :setup_dashboard_user

  describe "calendar discovery runs off the LiveView process" do
    # Holds one discovery request until the test sends it `:release`, so the
    # test can act while discovery is still in flight; every other request
    # answers at once. Discovery spreads its requests over several processes,
    # so the gate is shared rather than kept per process. `hold_next/1` arms
    # it for the next request.
    defp stub_held_discovery do
      test_pid = self()
      gate = :atomics.new(1, [])

      stub(Tymeslot.HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
        if :atomics.compare_exchange(gate, 1, 0, 1) == :ok do
          send(test_pid, {:discovery_request, self()})

          receive do
            :release -> :ok
          end
        end

        {:ok, %Req.Response{status: 207, body: @calendar_listing}}
      end)

      gate
    end

    defp hold_next(gate), do: :atomics.put(gate, 1, 0)

    defp open_caldav_form(conn) do
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='connect_provider'][phx-value-provider='caldav']")
      |> render_click()

      view
    end

    defp submit_discovery(view) do
      view
      |> form("#calendar-discovery-form-caldav", %{
        "integration" => %{
          "name" => "My CalDAV",
          "url" => "https://caldav.example.com",
          "username" => "user",
          "password" => "pass"
        }
      })
      |> render_submit()
    end

    @tag :capture_log
    test "the form keeps answering events while discovery waits, then lists the calendars",
         %{conn: conn} do
      stub_held_discovery()
      view = open_caldav_form(conn)

      assert submit_discovery(view) =~ "Discovering..."
      assert_receive {:discovery_request, request_pid}

      # Answered while the discovery request is still held.
      view
      |> element("#calendar-discovery-form-caldav input[name='integration[url]']")
      |> render_blur(%{"value" => "not a url"})

      assert has_element?(
               view,
               "#calendar-discovery-form-caldav",
               "Please enter a valid server URL"
             )

      send(request_pid, :release)
      html = render_async(view)

      assert html =~ "Work"
      assert html =~ "Personal"
      refute html =~ "Discovering..."
    end

    @tag :capture_log
    test "going back to the provider list stops the running discovery", %{conn: conn} do
      stub_held_discovery()
      view = open_caldav_form(conn)

      submit_discovery(view)
      assert_receive {:discovery_request, request_pid}
      ref = Process.monitor(request_pid)

      view
      |> element("#calendar-config-view button[phx-click='back_to_providers']")
      |> render_click()

      assert_receive {:DOWN, ^ref, :process, ^request_pid, {:shutdown, :cancel}}

      assert has_element?(
               view,
               "button[phx-click='connect_provider'][phx-value-provider='caldav']"
             )

      refute render(view) =~ "Something went wrong"
    end

    @tag :capture_log
    test "submitting again stops the earlier discovery and applies the later one",
         %{conn: conn} do
      gate = stub_held_discovery()
      view = open_caldav_form(conn)

      submit_discovery(view)
      assert_receive {:discovery_request, first_pid}
      first_ref = Process.monitor(first_pid)

      hold_next(gate)
      submit_discovery(view)
      assert_receive {:DOWN, ^first_ref, :process, ^first_pid, {:shutdown, :cancel}}
      assert_receive {:discovery_request, second_pid}
      refute second_pid == first_pid

      send(second_pid, :release)
      html = render_async(view)

      assert html =~ "Work"
      assert html =~ "Personal"
    end
  end
end
