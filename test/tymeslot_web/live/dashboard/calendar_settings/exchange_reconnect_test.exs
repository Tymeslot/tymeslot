defmodule TymeslotWeb.Dashboard.CalendarSettings.ExchangeReconnectTest do
  @moduledoc """
  Reconnecting an Exchange connection from the dashboard, through the
  reconnect form and its calendar picker to the stored integration: the
  calendars of the other people's mailboxes it lists come through with the
  owner's choices, and a meeting type booking into one still books there.
  """

  # Not async: Mox runs in global mode, so the circuit-breaker processes the
  # discovery spawns see the HTTP stub.
  use TymeslotWeb.LiveCase, async: false

  @moduletag :live
  @moduletag :calendar
  @moduletag :integrations
  @moduletag sync: :mox_global

  import Mox
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.ExchangeFixtures
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Exchange.Provider
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Integrations.Calendar.Shared.DiscoveryCache
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption

  @endpoint_url "https://mail.example.com/EWS/Exchange.asmx"

  setup :set_mox_global
  setup :verify_on_exit!
  setup :setup_dashboard_user

  setup do
    DiscoveryCache.clear_all()
    :ok
  end

  # Answers the login's own `FindFolder` with its calendar, `cal-1`, and
  # tells the test the connect options each request was sent with.
  defp stub_exchange do
    test_pid = self()

    stub(Tymeslot.HTTPClientMock, :post, fn _url, body, _headers, opts ->
      send(test_pid, {:connect_options, opts[:connect_options]})

      {:ok,
       %Req.Response{
         status: 200,
         body:
           ExchangeFixtures.discovery_response(body, ExchangeFixtures.find_folder_response(), %{})
       }}
    end)
  end

  defp exchange(user, attrs \\ []) do
    insert(
      :calendar_integration,
      Keyword.merge(
        [
          user: user,
          name: "Office",
          provider: "exchange",
          base_url: @endpoint_url,
          username_encrypted: Encryption.encrypt("sam@example.com"),
          password_encrypted: Encryption.encrypt("expired"),
          provider_account_email: "sam@example.com",
          is_active: true,
          needs_reauth: true,
          delegated_mailboxes: ["alex@example.com", "blair@example.com"],
          calendar_list: [
            %CalendarEntry{id: "cal-1", name: "Calendar", selected: true, primary: true},
            %CalendarEntry{
              id: "alex-cal",
              name: "Calendar",
              selected: true,
              owner_address: "alex@example.com"
            },
            %CalendarEntry{
              id: "blair-cal",
              name: "Calendar",
              selected: true,
              blocks_availability: false,
              owner_address: "blair@example.com"
            }
          ]
        ],
        attrs
      )
    )
  end

  defp reconnect(conn, integration) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

    view
    |> element("button[phx-click='show_reconnect'][phx-value-id='#{integration.id}']")
    |> render_click()

    view
    |> form("form[phx-submit='reconnect_caldav_discover']",
      reconnect: %{url: @endpoint_url, username: "sam@example.com", password: "renewed"}
    )
    |> render_submit()

    render_async(view, 5_000)
    view
  end

  test "keeps the delegated calendars with the owner's choices, and bookings in them",
       %{conn: conn, user: user} do
    integration = exchange(user)

    meeting_type =
      insert(:meeting_type,
        user: user,
        calendar_integration_id: integration.id,
        target_calendar_id: "alex-cal"
      )

    stub_exchange()
    view = reconnect(conn, integration)

    # The picker comes up with what the integration syncs now ticked.
    assert has_element?(view, "input[type=checkbox][checked][value='cal-1']")
    assert has_element?(view, "input[type=checkbox][checked][disabled][value='alex-cal']")
    assert has_element?(view, "input[type=checkbox][checked][value='blair-cal']")

    view |> form("#caldav-reconnect-calendars-form") |> render_submit()

    row = Repo.get!(CalendarIntegrationSchema, integration.id)

    assert Enum.map(row.calendar_list, &{&1.id, &1.selected, &1.blocks_availability}) == [
             {"cal-1", true, true},
             {"alex-cal", true, true},
             {"blair-cal", true, false}
           ]

    assert row.delegated_mailboxes == ["alex@example.com", "blair@example.com"]
    assert Encryption.decrypt(row.password_encrypted) == "renewed"

    booking_client =
      meeting_type
      |> BookingIntegrationResolver.resolve()
      |> Provider.build_booking_client_config()

    assert booking_client.booking_folder_id == "alex-cal"
  end

  test "names whose calendar each entry is, and hides Exchange's folder ids",
       %{conn: conn, user: user} do
    integration = exchange(user)

    stub_exchange()
    view = reconnect(conn, integration)

    assert view |> element("label[for='reconnect-calendar-alex-cal']") |> render() =~
             "Calendar (alex@example.com)"

    assert view |> element("label[for='reconnect-calendar-blair-cal']") |> render() =~
             "Calendar (blair@example.com)"

    own = "label[for='reconnect-calendar-cal-1'] div"
    assert has_element?(view, own, "Calendar")
    refute has_element?(view, own, "@example.com")
    refute has_element?(view, own, "cal-1")
  end

  test "reconnects a server with a self-signed certificate the integration accepts",
       %{conn: conn, user: user} do
    integration = exchange(user, verify_ssl: false)

    stub_exchange()
    view = reconnect(conn, integration)

    assert_received {:connect_options, [transport_opts: [verify: :verify_none]]}
    assert has_element?(view, "#caldav-reconnect-calendars-form")
  end
end
