defmodule TymeslotWeb.Dashboard.CalendarSettings.ComponentsTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :utils
  @moduletag :calendar

  import Phoenix.LiveViewTest
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias TymeslotWeb.Dashboard.CalendarSettings.Components

  describe "connected_calendars_section" do
    test "renders nothing when integrations list is empty" do
      assigns = %{
        integrations: [],
        myself: "target"
      }

      html = render_component(&Components.connected_calendars_section/1, assigns)
      assert html == ""
    end

    test "renders integrations when list is not empty" do
      integration = %{
        id: 1,
        name: "My Calendar",
        provider: "google",
        is_active: true,
        needs_reauth: false,
        calendar_list: [],
        calendar_paths: [],
        base_url: nil,
        is_primary: true,
        default_booking_calendar_id: nil,
        provider_account_email: nil
      }

      assigns = %{
        integrations: [integration],
        is_refreshing: false,
        myself: "target"
      }

      html = render_component(&Components.connected_calendars_section/1, assigns)
      assert html =~ "Active for Conflict Checking"
      assert html =~ "My Calendar"
    end

    test "shows a calendar the system paused apart from those checked, booking into none" do
      paused = %{
        id: 1,
        name: "My Calendar",
        provider: "caldav",
        is_active: true,
        needs_reauth: false,
        paused_by_system_at: ~U[2026-12-23 02:00:00Z],
        calendar_list: [%CalendarEntry{id: "work", path: "work", name: "Work", selected: true}],
        calendar_paths: ["work"],
        base_url: nil,
        is_primary: false,
        default_booking_calendar_id: "work",
        provider_account_email: nil
      }

      assigns = %{integrations: [paused], is_refreshing: false, myself: "target"}
      html = render_component(&Components.connected_calendars_section/1, assigns)

      assert html =~ "Paused After Repeated Failures"
      assert html =~ "If you have another calendar connected, you can switch this one off"
      refute html =~ "Active for Conflict Checking"
      refute html =~ "ignored during conflict checking"
      refute html =~ "books into"

      checked = %{paused | paused_by_system_at: nil}

      html =
        render_component(&Components.connected_calendars_section/1, %{
          assigns
          | integrations: [checked]
        })

      assert html =~ "books into"
      refute html =~ "Paused After Repeated Failures"
    end
  end

  describe "config_view" do
    test "renders config view for nextcloud" do
      assigns = %{
        selected_provider: :nextcloud,
        myself: "target",
        security_metadata: %{},
        form_errors: %{},
        form_values: %{},
        discovered_calendars: [],
        show_calendar_selection: false,
        discovery_credentials: %{},
        is_saving: false
      }

      html = render_component(&Components.config_view/1, assigns)
      assert html =~ "Nextcloud"
      assert html =~ "Server URL"
    end

    test "renders config view for baikal" do
      assigns = %{
        selected_provider: :baikal,
        myself: "target",
        security_metadata: %{},
        form_errors: %{},
        form_values: %{},
        discovered_calendars: [],
        show_calendar_selection: false,
        discovery_credentials: %{},
        is_saving: false
      }

      html = render_component(&Components.config_view/1, assigns)
      assert html =~ "Baikal"
      assert html =~ "PHP-based CalDAV/CardDAV server"
    end

    test "renders fallback for unknown provider" do
      assigns = %{
        selected_provider: :unknown,
        myself: "target",
        security_metadata: %{},
        form_errors: %{},
        form_values: %{},
        discovered_calendars: [],
        show_calendar_selection: false,
        discovery_credentials: %{},
        is_saving: false
      }

      html = render_component(&Components.config_view/1, assigns)
      assert html =~ "Configuration form not available"
    end
  end
end
