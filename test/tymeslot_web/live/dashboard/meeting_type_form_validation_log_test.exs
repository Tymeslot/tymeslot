defmodule TymeslotWeb.Dashboard.MeetingTypeFormValidationLogTest do
  # async: false - lowers the primary Logger level to see every line a change
  # to the form writes.
  use TymeslotWeb.LiveCase, async: false

  @moduletag :meeting_types
  @moduletag :live
  @moduletag sync: :logger

  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.MeetingTypes
  alias Tymeslot.Test.LogCapture

  setup :setup_dashboard_user

  test "editing a meeting type writes no security event", %{conn: conn, user: user} do
    meeting_type = insert(:meeting_type, user: user, name: "Check-in")
    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

    view
    |> element("[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
    |> render_click()

    LogCapture.with_capture([logger_level: :debug, scope: :test], fn ->
      view
      |> element(~s|input[name="meeting_type[name]"]|)
      |> render_change(%{"meeting_type" => %{"name" => "Quick check-in"}})
    end)

    # The change was checked as a whole and saved, so the validators did run.
    assert MeetingTypes.get_meeting_type(meeting_type.id, user.id).name == "Quick check-in"

    messages = Enum.map(LogCapture.drain(), &LogCapture.message_text(&1.msg))
    assert Enum.filter(messages, &(&1 == "Security event")) == []
  end
end
