defmodule TymeslotWeb.Dashboard.BookingsManagementTelemetryTest do
  @moduledoc """
  The events the host's meetings list emits, driven through the list. Their
  metadata is the bounded tags only: no ids, and a result as `:ok` or `:error`.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :meetings
  @moduletag :live

  import Tymeslot.Factory
  import Tymeslot.AuthTestHelpers

  alias Plug.Test
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks

  @prefix [:tymeslot, :dashboard, :meetings]

  setup %{conn: conn} do
    TestMocks.setup_email_mocks()

    user = insert(:user, onboarding_completed_at: DateTime.utc_now())
    insert(:profile, user: user)
    conn = conn |> Test.init_test_session(%{}) |> fetch_session() |> log_in_user(user)

    %{conn: conn, user: user}
  end

  defp meeting_for(user, attrs \\ []) do
    insert(
      :meeting,
      Keyword.merge([organizer_user_id: user.id, organizer_email: user.email], attrs)
    )
  end

  defp send_to_component(view, event, params),
    do: view |> with_target("#bookings-management") |> render_click(event, params)

  describe "the list" do
    test "loading and filtering carry the filter and nothing else", %{conn: conn, user: user} do
      meeting_for(user)
      ref = TelemetryCapture.attach([@prefix ++ [:load, :stop], @prefix ++ [:filter]])

      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")

      assert_received {@prefix ++ [:load, :stop], ^ref, %{items: 1}, %{filter: "upcoming"}}

      view |> element("button", "Past") |> render_click()

      assert_received {@prefix ++ [:filter], ^ref, %{}, %{filter: "past"}}
      assert_received {@prefix ++ [:load, :stop], ^ref, %{items: 0}, %{filter: "past"}}
    end

    test "loading more carries the filter and whether there is more", %{conn: conn, user: user} do
      for i <- 1..25 do
        meeting_for(user,
          start_time: DateTime.add(DateTime.utc_now(), i, :hour),
          end_time: DateTime.add(DateTime.utc_now(), i * 60 + 30, :minute)
        )
      end

      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")

      ref =
        TelemetryCapture.attach([@prefix ++ [:load_more, :start], @prefix ++ [:load_more, :stop]])

      view |> element("button", "Load more meetings") |> render_click()

      assert_received {@prefix ++ [:load_more, :start], ^ref, %{}, %{filter: "upcoming"}}

      assert_received {@prefix ++ [:load_more, :stop], ^ref, %{items: 5},
                       %{filter: "upcoming", has_more: false}}
    end
  end

  describe "cancelling" do
    test "opening and confirming carry no ids, the result is :ok", %{conn: conn, user: user} do
      meeting = meeting_for(user, attendee_name: "To Cancel")
      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")
      ref = TelemetryCapture.attach([@prefix ++ [:cancel, :open], @prefix ++ [:cancel, :confirm]])

      view |> element("#cancel-meeting-#{meeting.id}") |> render_click()
      assert_received {@prefix ++ [:cancel, :open], ^ref, %{}, metadata}
      assert metadata == %{}

      view |> form("#cancel-meeting-form") |> render_submit()
      assert_received {@prefix ++ [:cancel, :confirm], ^ref, %{}, confirmed}
      assert confirmed == %{result: :ok}
    end

    test "a meeting the rules refuse emits blocked without the reason", %{conn: conn, user: user} do
      started =
        meeting_for(user,
          start_time: DateTime.add(DateTime.utc_now(), -5, :minute),
          end_time: DateTime.add(DateTime.utc_now(), 25, :minute)
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")
      ref = TelemetryCapture.attach([@prefix ++ [:cancel, :blocked]])

      send_to_component(view, "show_cancel_modal", %{"id" => started.id})

      assert_received {@prefix ++ [:cancel, :blocked], ^ref, %{}, metadata}
      assert metadata == %{}
    end

    test "a malformed id emits validation_failed without the reason", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")
      ref = TelemetryCapture.attach([@prefix ++ [:cancel, :validation_failed]])

      send_to_component(view, "show_cancel_modal", %{"id" => "not-a-uuid"})

      assert_received {@prefix ++ [:cancel, :validation_failed], ^ref, %{}, metadata}
      assert metadata == %{}
    end
  end

  describe "rescheduling" do
    test "opening and sending carry no ids, the result is :ok", %{conn: conn, user: user} do
      meeting_for(user, attendee_name: "To Reschedule")
      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")

      ref =
        TelemetryCapture.attach([
          @prefix ++ [:reschedule, :open],
          @prefix ++ [:reschedule, :confirm]
        ])

      view |> element("button", "Reschedule") |> render_click()
      assert_received {@prefix ++ [:reschedule, :open], ^ref, %{}, metadata}
      assert metadata == %{}

      view |> element("button", "Send Request") |> render_click()
      assert_received {@prefix ++ [:reschedule, :confirm], ^ref, %{}, confirmed}
      assert confirmed == %{result: :ok}
    end

    test "a meeting the rules refuse emits blocked without the reason", %{conn: conn, user: user} do
      started =
        meeting_for(user,
          start_time: DateTime.add(DateTime.utc_now(), -5, :minute),
          end_time: DateTime.add(DateTime.utc_now(), 25, :minute)
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")
      ref = TelemetryCapture.attach([@prefix ++ [:reschedule, :blocked]])

      send_to_component(view, "show_reschedule_modal", %{"id" => started.id})

      assert_received {@prefix ++ [:reschedule, :blocked], ^ref, %{}, metadata}
      assert metadata == %{}
    end
  end
end
