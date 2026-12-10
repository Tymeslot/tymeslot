defmodule TymeslotWeb.Dashboard.CalendarSettings.ExchangeDelegatedMailboxesTest do
  @moduledoc """
  Listing other people's mailboxes on an Exchange connection from the
  dashboard: in the connection form, through discovery and the calendar
  choice to the stored integration, and afterwards in the Manage calendars
  modal, where a mailbox is added or removed and its calendar found again.
  """

  # Not async: Mox runs in global mode, so the circuit-breaker processes the
  # discovery spawns, and the task the modal saves in, see the HTTP stub.
  use TymeslotWeb.LiveCase, async: false

  @moduletag :live
  @moduletag :calendar
  @moduletag :integrations
  @moduletag sync: :mox_global

  import Mox
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.ExchangeFixtures
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Shared.DiscoveryCache
  alias Tymeslot.Repo

  @endpoint_url "https://mail.example.com/EWS/Exchange.asmx"

  setup :set_mox_global
  setup :verify_on_exit!
  setup :setup_dashboard_user

  setup do
    DiscoveryCache.clear_all()
    :ok
  end

  # Answers the login's own `FindFolder` with its calendar and each `GetFolder`
  # with the response `delegated` holds for the address it asks about, and
  # tells the test which addresses were asked about.
  defp stub_exchange(delegated) do
    test_pid = self()

    stub(Tymeslot.HTTPClientMock, :post, fn _url, body, _headers, _opts ->
      case Regex.run(~r|<t:EmailAddress>([^<]+)</t:EmailAddress>|, body) do
        [_match, address] -> send(test_pid, {:get_folder, address})
        nil -> :ok
      end

      {:ok,
       %Req.Response{
         status: 200,
         body:
           ExchangeFixtures.discovery_response(
             body,
             ExchangeFixtures.find_folder_response(),
             delegated
           )
       }}
    end)
  end

  defp folder(id), do: ExchangeFixtures.get_folder_response(id, "Calendar")
  defp refused, do: ExchangeFixtures.failed_response("GetFolder", "ErrorAccessDenied")

  describe "the connection form" do
    defp open_exchange_form(conn) do
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='connect_provider'][phx-value-provider='exchange']")
      |> render_click()

      view
    end

    defp discover(view, delegated_mailboxes) do
      view
      |> form("#exchange-discovery-form", %{
        "integration" => %{
          "name" => "Office",
          "url" => @endpoint_url,
          "username" => "sam@example.com",
          "password" => "secret",
          "mailbox" => "sam@example.com",
          "delegated_mailboxes" => delegated_mailboxes
        }
      })
      |> render_submit()

      render_async(view)
    end

    test "lists each mailbox's calendar with its owner and stores the list on saving",
         %{conn: conn, user: user} do
      stub_exchange(%{
        "alex@example.com" => folder("alex-cal"),
        "jo@example.com" => folder("jo-cal")
      })

      view = open_exchange_form(conn)

      discover(view, "alex@example.com\nJo@example.com")

      assert_received {:get_folder, "alex@example.com"}
      assert_received {:get_folder, "jo@example.com"}

      assert has_element?(view, "#exchange-integration-form label", "Calendar (alex@example.com)")
      assert has_element?(view, "#exchange-integration-form label", "Calendar (jo@example.com)")

      view |> form("#exchange-integration-form") |> render_submit()

      assert [integration] = Calendar.list_integrations(user.id)
      assert integration.delegated_mailboxes == ["alex@example.com", "jo@example.com"]

      assert Enum.map(integration.calendar_list, &{&1.id, &1.owner_address}) == [
               {"cal-1", nil},
               {"alex-cal", "alex@example.com"},
               {"jo-cal", "jo@example.com"}
             ]
    end

    test "shows a mailbox the login cannot open on the list of mailboxes",
         %{conn: conn, user: user} do
      stub_exchange(%{"jo@example.com" => refused()})
      view = open_exchange_form(conn)

      discover(view, "jo@example.com")

      assert has_element?(
               view,
               "#exchange_delegated_mailboxes-error",
               "Tymeslot could not open the calendar of jo@example.com"
             )

      assert has_element?(view, "#exchange-discovery-form")
      assert Calendar.list_integrations(user.id) == []
    end

    test "names an address that is not one before asking the server", %{conn: conn} do
      expect(Tymeslot.HTTPClientMock, :post, 0, fn _url, _body, _headers, _opts -> :unused end)
      view = open_exchange_form(conn)

      discover(view, "alex@example.com\nnot an address")

      assert has_element?(
               view,
               "#exchange_delegated_mailboxes-error",
               "not an address is not a valid mailbox address"
             )
    end
  end

  describe "the Manage calendars modal" do
    defp exchange(user, attrs) do
      insert(
        :calendar_integration,
        Keyword.merge(
          [
            user: user,
            provider: "exchange",
            base_url: @endpoint_url,
            provider_account_email: "sam@example.com",
            calendar_list: [
              %{
                "id" => "cal-1",
                "path" => "cal-1",
                "name" => "Calendar",
                "selected" => true,
                "primary" => true
              }
            ]
          ],
          attrs
        )
      )
    end

    defp open_manage_modal(conn, integration) do
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='manage_calendars'][phx-value-id='#{integration.id}']")
      |> render_click()

      view
    end

    defp add_mailbox(view, address) do
      view
      |> form("#calendar-selection-mailboxes-add", %{"address" => address})
      |> render_submit()

      render_async(view)
    end

    defp stored(integration), do: Repo.get!(CalendarIntegrationSchema, integration.id)

    test "adding a mailbox lists its calendar", %{conn: conn, user: user} do
      integration = exchange(user, [])
      stub_exchange(%{"alex@example.com" => folder("alex-cal")})
      view = open_manage_modal(conn, integration)

      add_mailbox(view, "alex@example.com")

      assert stored(integration).delegated_mailboxes == ["alex@example.com"]

      assert has_element?(
               view,
               "#calendar-selection-mailboxes li[data-address='alex@example.com']"
             )

      assert has_element?(
               view,
               "#calendar-selection li[data-calendar-id='alex-cal']",
               "Calendar (alex@example.com)"
             )
    end

    defp with_alex(user) do
      exchange(user,
        delegated_mailboxes: ["alex@example.com"],
        calendar_list: [
          %{"id" => "cal-1", "path" => "cal-1", "name" => "Calendar", "selected" => true},
          %{
            "id" => "alex-cal",
            "path" => "alex-cal",
            "name" => "Calendar",
            "selected" => true,
            "owner_address" => "alex@example.com"
          }
        ]
      )
    end

    defp remove_alex(view) do
      view
      |> element("#calendar-selection-mailboxes li[data-address='alex@example.com'] button")
      |> render_click()

      render_async(view)
    end

    test "removing a mailbox drops its calendar", %{conn: conn, user: user} do
      integration = with_alex(user)
      stub_exchange(%{})
      view = open_manage_modal(conn, integration)
      assert has_element?(view, "#calendar-selection li[data-calendar-id='alex-cal']")

      remove_alex(view)

      assert stored(integration).delegated_mailboxes == []
      refute has_element?(view, "#calendar-selection li[data-calendar-id='alex-cal']")
      refute has_element?(view, "#calendar-selection-mailboxes li[data-address]")

      # The focused remove button went with its row, so focus is put on the
      # field that stays rather than left to fall out of the dialog.
      assert_push_event(view, "focus", %{id: "calendar-selection-mailboxes-address"})
    end

    test "a removal the server refuses is reported under the list, not on the add field",
         %{conn: conn, user: user} do
      integration = with_alex(user)

      stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %Req.Response{status: 503, body: "Service Unavailable"}}
      end)

      view = open_manage_modal(conn, integration)

      remove_alex(view)

      assert has_element?(view, "#calendar-selection-mailboxes-remove-error[role='alert']")
      refute has_element?(view, "#calendar-selection-mailboxes-address[aria-invalid]")
      refute has_element?(view, "#calendar-selection-mailboxes-address-error")

      assert has_element?(
               view,
               "#calendar-selection-mailboxes li[data-address='alex@example.com']"
             )

      assert stored(integration).delegated_mailboxes == ["alex@example.com"]

      # Disabled while it was saved, the remove button lost focus; its row is
      # still there, so focus goes back to it.
      assert_push_event(view, "focus", %{id: "calendar-selection-mailboxes-remove-0"})
      assert has_element?(view, "#calendar-selection-mailboxes-remove-0")
    end

    test "a removal a meeting type still books into is refused under the list, naming it",
         %{conn: conn, user: user} do
      integration = with_alex(user)

      insert(:meeting_type,
        user: user,
        name: "Intro call",
        calendar_integration_id: integration.id,
        target_calendar_id: "alex-cal"
      )

      stub_exchange(%{})
      view = open_manage_modal(conn, integration)

      remove_alex(view)

      assert view
             |> element("#calendar-selection-mailboxes-remove-error")
             |> render() =~
               "Intro call books into this mailbox&#39;s calendar. Choose another calendar for it first."

      assert has_element?(
               view,
               "#calendar-selection-mailboxes li[data-address='alex@example.com']"
             )

      assert stored(integration).delegated_mailboxes == ["alex@example.com"]
    end

    test "a mailbox the login cannot open is named and nothing changes",
         %{conn: conn, user: user} do
      integration = exchange(user, [])
      before = stored(integration)
      stub_exchange(%{"jo@example.com" => refused()})
      view = open_manage_modal(conn, integration)

      add_mailbox(view, "jo@example.com")

      assert has_element?(
               view,
               "#calendar-selection-mailboxes-address-error",
               "Tymeslot could not open the calendar of jo@example.com"
             )

      refute has_element?(view, "#calendar-selection-mailboxes-remove-error")

      # Kept in the field, to correct or remove, and focus goes back to it.
      assert has_element?(view, "#calendar-selection-mailboxes-address[value='jo@example.com']")
      assert_push_event(view, "focus", %{id: "calendar-selection-mailboxes-address"})

      row = stored(integration)
      assert row.delegated_mailboxes == []
      assert row.calendar_list == before.calendar_list
    end

    test "is offered for an Exchange connection only", %{conn: conn, user: user} do
      google = insert(:calendar_integration, user: user, provider: "google")
      view = open_manage_modal(conn, google)

      refute has_element?(view, "#calendar-selection-mailboxes")
    end
  end
end
