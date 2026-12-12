defmodule TymeslotWeb.Dashboard.ComponentDispatchTest do
  use ExUnit.Case, async: true

  @moduletag :unit
  @moduletag :dashboard

  alias Tymeslot.Agenda.Day
  alias Tymeslot.EmailSending.Settings
  alias Tymeslot.Profiles
  alias TymeslotWeb.Dashboard.AutomationSettingsComponent
  alias TymeslotWeb.Dashboard.BookingsManagementComponent
  alias TymeslotWeb.Dashboard.Calendar.CalendarSurface
  alias TymeslotWeb.Dashboard.CalendarSettingsComponent
  alias TymeslotWeb.Dashboard.ComponentDispatch
  alias TymeslotWeb.Dashboard.DashboardOverviewComponent
  alias TymeslotWeb.Dashboard.Locations.LocationsComponent
  alias TymeslotWeb.Dashboard.ProfileSettingsComponent
  alias TymeslotWeb.Dashboard.ScheduleSettingsComponent
  alias TymeslotWeb.Dashboard.ServiceSettingsComponent
  alias TymeslotWeb.Dashboard.ThemeSettingsComponent
  alias TymeslotWeb.Dashboard.VideoSettingsComponent
  alias TymeslotWeb.Live.Dashboard.EmbedSettingsComponent

  describe "component_id/1" do
    test "stringifies the action atom" do
      assert ComponentDispatch.component_id(:meeting_settings) == "meeting_settings"
      assert ComponentDispatch.component_id(:calendar) == "calendar"
    end
  end

  describe "component_for_action/2 — built-in actions" do
    @core_mapping [
      {:overview, DashboardOverviewComponent},
      {:settings, ProfileSettingsComponent},
      {:availability, ScheduleSettingsComponent},
      {:meeting_settings, ServiceSettingsComponent},
      {:locations, LocationsComponent},
      {:calendar, CalendarSurface},
      {:calendar_integration, CalendarSettingsComponent},
      {:video_integration, VideoSettingsComponent},
      {:automation, AutomationSettingsComponent},
      {:theme, ThemeSettingsComponent},
      {:theme_customization, ThemeSettingsComponent},
      {:meetings, BookingsManagementComponent},
      {:embed, EmbedSettingsComponent}
    ]

    for {action, expected} <- @core_mapping do
      test "#{action} resolves to #{inspect(expected)}" do
        # The extensions map must not override a built-in action.
        assert ComponentDispatch.component_for_action(unquote(action), %{
                 unquote(action) => :should_be_ignored
               }) == unquote(expected)
      end
    end
  end

  describe "component_for_action/2 — extension fallback" do
    test "resolves an unknown action to its registered extension component" do
      assert ComponentDispatch.component_for_action(:my_extension, %{
               my_extension: SomeExternalComponent
             }) == SomeExternalComponent
    end

    test "falls back to DashboardOverviewComponent when no extension is registered" do
      assert ComponentDispatch.component_for_action(:unknown, %{}) ==
               DashboardOverviewComponent
    end

    test "tolerates a nil extensions map" do
      assert ComponentDispatch.component_for_action(:unknown, nil) ==
               DashboardOverviewComponent
    end
  end

  describe "props_for_action/1" do
    test ":overview surfaces the agenda and the refused bookings notice as shared_data" do
      agenda = %Day{today: [%{id: 1}]}
      notice = %{count: 1, last_refused_at: ~U[2026-12-10 09:00:00Z], room_at: nil}
      assigns = %{live_action: :overview, agenda: agenda, refused_bookings: notice}

      assert ComponentDispatch.props_for_action(assigns) ==
               %{shared_data: %{agenda: agenda, refused_bookings: notice}}
    end

    test ":overview defaults the agenda to an empty Day when missing" do
      assert ComponentDispatch.props_for_action(%{live_action: :overview}) ==
               %{shared_data: %{agenda: %Day{}, refused_bookings: nil}}
    end

    test ":settings prefills the profile timezone from the detected timezone" do
      assigns = %{
        live_action: :settings,
        profile: %{timezone: nil},
        detected_timezone: "Europe/London"
      }

      assert %{profile: %{timezone: "Europe/London"}} =
               ComponentDispatch.props_for_action(assigns)
    end

    # The page shows the clock the booking engine reads, not the browser's.
    test ":availability gives a profile with no timezone the default one, not the detected one" do
      assigns = %{
        live_action: :availability,
        profile: %{timezone: nil},
        detected_timezone: "Europe/London"
      }

      default = Profiles.get_default_timezone()
      assert %{profile: %{timezone: ^default}} = ComponentDispatch.props_for_action(assigns)
    end

    test ":settings keeps an existing profile timezone instead of overriding" do
      assigns = %{
        live_action: :settings,
        profile: %{timezone: "America/New_York"},
        detected_timezone: "Europe/London"
      }

      assert %{profile: %{timezone: "America/New_York"}} =
               ComponentDispatch.props_for_action(assigns)
    end

    test ":settings passes only the loaded SMTP view through shared data" do
      settings = %Settings{from_name: "Booking team", from_address: "bookings@example.com"}

      assigns = %{
        live_action: :settings,
        profile: %{timezone: "Etc/UTC"},
        smtp_settings: settings,
        smtp_settings_loaded: true
      }

      assert %{shared_data: %{smtp_settings: ^settings, smtp_settings_loaded: true}} =
               ComponentDispatch.props_for_action(assigns)

      assert %{shared_data: %{smtp_settings: nil, smtp_settings_loaded: false}} =
               ComponentDispatch.props_for_action(%{live_action: :settings, profile: nil})
    end

    test "other actions return an empty prop map" do
      assert ComponentDispatch.props_for_action(%{live_action: :calendar}) == %{}
      assert ComponentDispatch.props_for_action(%{live_action: :automation}) == %{}
      assert ComponentDispatch.props_for_action(%{live_action: :embed}) == %{}
    end
  end

  describe "should_render_feature?/2" do
    test "returns true when no feature gates are configured" do
      assert ComponentDispatch.should_render_feature?(:meetings, %{})
    end

    test "returns true when the action is not in the gates map" do
      assigns = %{dashboard_feature_gates: %{automation: :automations_allowed}}
      assert ComponentDispatch.should_render_feature?(:meetings, assigns)
    end

    test "returns the assign value pointed to by the gate" do
      assigns = %{
        dashboard_feature_gates: %{automation: :automations_allowed},
        automations_allowed: true
      }

      assert ComponentDispatch.should_render_feature?(:automation, assigns)
    end

    test "returns false when the gating assign is false" do
      assigns = %{
        dashboard_feature_gates: %{automation: :automations_allowed},
        automations_allowed: false
      }

      refute ComponentDispatch.should_render_feature?(:automation, assigns)
    end

    test "defaults to true when the gating assign is missing entirely" do
      assigns = %{dashboard_feature_gates: %{automation: :automations_allowed}}
      assert ComponentDispatch.should_render_feature?(:automation, assigns)
    end
  end
end
