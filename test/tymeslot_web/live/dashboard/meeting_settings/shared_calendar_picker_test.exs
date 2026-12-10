defmodule TymeslotWeb.Dashboard.MeetingSettings.SharedCalendarPickerTest do
  @moduledoc """
  The meeting type's booking destination picker for an account that holds
  calendars other people share with it: a shared calendar the account may
  write to is offered under its owner's name, and one it may only read is
  neither offered nor accepted on save.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :calendar
  @moduletag :live

  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.MeetingTypes

  setup :setup_dashboard_user

  setup %{user: user} do
    integration =
      insert(:calendar_integration,
        user: user,
        provider: "outlook",
        provider_account_email: "host@example.com",
        calendar_list: [
          %{"id" => "own-default", "name" => "Work", "selected" => true, "primary" => true},
          %{
            "id" => "alex-delegated",
            "name" => "Calendar",
            "selected" => true,
            "owner_name" => "Alex Smith",
            "owner_address" => "alex@example.com"
          },
          %{
            "id" => "jo-read-only",
            "name" => "Calendar",
            "selected" => true,
            "read_only" => true,
            "owner_name" => "Jo Bloggs",
            "owner_address" => "jo@example.com"
          }
        ]
      )

    %{integration: integration}
  end

  test "the destination picker names the shared calendar's owner", ctx do
    view = open_booking_settings(ctx)

    assert has_element?(view, "button[phx-click*='alex-delegated']", "Calendar (Alex Smith)")
    assert has_element?(view, "button[phx-click*='own-default']", "Work")
    refute has_element?(view, "button[phx-click*='own-default']", "(")
  end

  test "a read-only shared calendar is never offered as the booking destination", ctx do
    view = open_booking_settings(ctx)

    assert has_element?(view, "button[phx-click*='alex-delegated']")
    refute has_element?(view, "button[phx-click*='jo-read-only']")
    refute render(view) =~ "Jo Bloggs"

    assert {:error, :target_calendar_invalid} =
             MeetingTypes.create_meeting_type_from_form(
               ctx.user.id,
               %{
                 "name" => "Consultation",
                 "duration" => "30",
                 "is_active" => "true",
                 "calendar_integration_id" => ctx.integration.id,
                 "target_calendar_id" => "jo-read-only"
               },
               %{
                 meeting_mode: "in_person",
                 selected_icon: "hero-clock",
                 selected_video_integration_id: nil
               }
             )
  end

  defp open_booking_settings(%{conn: conn, user: user, integration: integration}) do
    meeting_type =
      insert(:meeting_type,
        user: user,
        calendar_integration_id: integration.id,
        target_calendar_id: "alex-delegated"
      )

    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

    view
    |> element("[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
    |> render_click()

    view
  end
end
