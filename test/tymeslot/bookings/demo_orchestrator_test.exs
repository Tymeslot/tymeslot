defmodule Tymeslot.Bookings.DemoOrchestratorTest do
  use Tymeslot.DataCase, async: true

  @moduletag :bookings

  alias Ecto.Changeset
  alias Tymeslot.Bookings.DemoOrchestrator
  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes.BookerChanges
  alias Tymeslot.TestMocks
  import Tymeslot.Factory
  import Tymeslot.PackageTestHelpers

  describe "submit_booking/2" do
    test "returns ok and mock meeting for valid params" do
      user = insert(:user)
      insert(:profile, user: user, full_name: "Test Organizer")

      params = %{
        meeting_params: %{
          organizer_user_id: user.id,
          duration: 30,
          date: "2026-01-10",
          time: "10:00",
          user_timezone: "America/New_York"
        },
        form_data: %{
          "name" => "John Doe",
          "email" => "john@example.com",
          "phone" => "1234567890",
          "company" => "ACME Corp",
          "message" => "Hello"
        }
      }

      assert {:ok, meeting} = DemoOrchestrator.submit_booking(params)
      assert meeting.attendee_name == "John Doe"
      assert meeting.organizer_user_id == user.id
      assert meeting.organizer_name == "Test Organizer"
      assert meeting.status == :confirmed
      assert meeting.duration == 30
      assert meeting.attendee_email == "john@example.com"
    end

    test "mocks status confirmed when the meeting type does not require approval" do
      user = insert(:user)
      insert(:profile, user: user, full_name: "Test Organizer")

      params = %{
        meeting_params: %{
          organizer_user_id: user.id,
          duration: 30,
          date: "2026-01-10",
          time: "10:00",
          user_timezone: "America/New_York",
          requires_approval: false
        },
        form_data: %{"name" => "John Doe", "email" => "john@example.com"}
      }

      assert {:ok, meeting} = DemoOrchestrator.submit_booking(params)
      assert meeting.status == :confirmed
    end

    test "mocks status awaiting_approval for a preview of a gated meeting type" do
      user = insert(:user)
      insert(:profile, user: user, full_name: "Test Organizer")

      params = %{
        meeting_params: %{
          organizer_user_id: user.id,
          duration: 30,
          date: "2026-01-10",
          time: "10:00",
          user_timezone: "America/New_York",
          requires_approval: true
        },
        form_data: %{"name" => "John Doe", "email" => "john@example.com"}
      }

      assert {:ok, meeting} = DemoOrchestrator.submit_booking(params)
      assert meeting.status == :awaiting_approval
    end

    test "returns error for invalid duration" do
      user = insert(:user)

      params = %{
        meeting_params: %{
          organizer_user_id: user.id,
          duration: -5,
          date: "2026-01-10",
          time: "10:00",
          user_timezone: "America/New_York"
        }
      }

      assert {:error, :invalid_duration} = DemoOrchestrator.submit_booking(params)
    end

    test "returns error for missing organizer" do
      params = %{
        meeting_params: %{
          organizer_user_id: 12_345,
          duration: 30,
          date: "2026-01-10",
          time: "10:00",
          user_timezone: "America/New_York"
        },
        form_data: %{
          "name" => "John Doe",
          "email" => "john@example.com"
        }
      }

      assert {:error, :organizer_not_found} = DemoOrchestrator.submit_booking(params)
    end

    test "handles different duration formats" do
      user = insert(:user)
      insert(:profile, user: user, full_name: "Test Organizer")

      base_params = %{
        meeting_params: %{
          organizer_user_id: user.id,
          date: "2026-01-10",
          time: "10:00",
          user_timezone: "America/New_York"
        },
        form_data: %{"name" => "John Doe", "email" => "john@example.com"}
      }

      # Test string duration "15min"
      params = put_in(base_params, [:meeting_params, :duration], "15min")
      assert {:ok, meeting} = DemoOrchestrator.submit_booking(params)
      assert meeting.duration == 15

      # Test string duration "45 m"
      params = put_in(base_params, [:meeting_params, :duration], "45 m")
      assert {:ok, meeting} = DemoOrchestrator.submit_booking(params)
      assert meeting.duration == 45
    end
  end

  describe "submit_booking/2 for a series" do
    setup do
      user = insert(:user)
      insert(:profile, user: user, timezone: "Europe/Berlin")
      %{user: user}
    end

    test "simulates every session at the host's wall-clock time, without manage links", %{
      user: user
    } do
      type =
        insert(:meeting_type,
          user: user,
          duration_minutes: 30,
          series_mode: :recurring,
          series_frequency: :weekly,
          series_interval: 1,
          series_min_occurrences: 2,
          series_max_occurrences: 4
        )

      # The clocks in Berlin go forward on 2026-03-29.
      request = %{mode: :recurring, first_start: ~U[2026-03-19 09:00:00Z], count: 3}

      assert {:ok, %{series: series, meetings: meetings}} = submit_series(user, type, request)

      assert Enum.map(meetings, & &1.start_time) ==
               [~U[2026-03-19 09:00:00Z], ~U[2026-03-26 09:00:00Z], ~U[2026-04-02 08:00:00Z]]

      assert Enum.map(meetings, & &1.end_time) ==
               [~U[2026-03-19 09:30:00Z], ~U[2026-03-26 09:30:00Z], ~U[2026-04-02 08:30:00Z]]

      assert Enum.map([series | meetings], & &1.uid) == [nil, nil, nil, nil]
      assert Enum.uniq(Enum.map(meetings, & &1.status)) == [:awaiting_approval]
      assert Repo.aggregate(MeetingSchema, :count) == 0
      assert Repo.aggregate(SeriesSchema, :count) == 0
    end

    test "simulates the sessions picked for a flexible series, in order", %{user: user} do
      type = flexible_type(user)
      starts = [~U[2026-03-19 09:00:00Z], ~U[2026-03-24 15:00:00Z]]

      assert {:ok, %{meetings: meetings}} =
               submit_series(user, type, %{mode: :flexible, starts: Enum.reverse(starts)})

      assert Enum.map(meetings, & &1.start_time) == starts
    end

    # A series is changed through its own links, whatever its type says of
    # single bookings.
    test "leaves a simulated series, not a single booking, to its booker", %{user: user} do
      type = user |> flexible_type() |> Changeset.change(allow_booker_changes: false)
      type = Repo.update!(type)
      starts = [~U[2026-03-19 09:00:00Z], ~U[2026-03-24 15:00:00Z]]

      assert {:ok, %{meetings: [_first, _second] = sessions}} =
               submit_series(user, type, %{mode: :flexible, starts: starts})

      assert Enum.reject(sessions, &BookerChanges.allowed?/1) == []

      assert {:ok, single} = submit_series(user, type, nil)
      refute BookerChanges.allowed?(single)
    end

    test "simulates every date of a package, each as long as it was planned", %{user: user} do
      TestMocks.setup_calendar_mocks()
      type = package_type(%{user: user})
      starts = [~U[2026-03-19 09:00:00Z], ~U[2026-03-24 15:00:00Z]]
      long_before = ~U[2026-01-01 00:00:00Z]

      for {start, minutes} <- Enum.zip(starts, [45, 90]),
          do: plan!(type, start, duration_minutes: minutes, now: long_before)

      planned = Repo.aggregate(MeetingSchema, :count)

      assert {:ok, %{meetings: meetings}} =
               submit_series(user, type, %{mode: :package, starts: starts})

      assert Enum.map(meetings, & &1.start_time) == starts

      assert Enum.map(meetings, & &1.end_time) ==
               [~U[2026-03-19 09:45:00Z], ~U[2026-03-24 16:30:00Z]]

      assert Repo.aggregate(MeetingSchema, :count) == planned

      assert submit_series(user, type, %{mode: :package, starts: tl(starts)}) ==
               {:error, :package_changed}
    end

    test "refuses a series the type would refuse", %{user: user} do
      type = flexible_type(user)
      one = %{mode: :flexible, starts: [~U[2026-03-19 09:00:00Z]]}
      recurring = %{mode: :recurring, first_start: ~U[2026-03-19 09:00:00Z], count: 2}

      assert submit_series(user, type, one) == {:error, :invalid_count}
      assert submit_series(user, type, recurring) == {:error, :series_not_offered}
      assert submit_series(user, %{id: nil}, recurring) == {:error, :series_not_offered}
    end

    defp flexible_type(user) do
      insert(:meeting_type,
        user: user,
        duration_minutes: 30,
        series_mode: :flexible,
        series_min_occurrences: 2,
        series_max_occurrences: 3
      )
    end

    defp submit_series(user, type, request) do
      DemoOrchestrator.submit_booking(%{
        meeting_params: %{
          organizer_user_id: user.id,
          meeting_type_id: type.id,
          duration: 30,
          date: "2026-03-19",
          time: "10:00",
          user_timezone: "Europe/Berlin",
          requires_approval: true,
          series: request
        },
        form_data: %{"name" => "Ada", "email" => "ada@example.com"}
      })
    end
  end

  describe "submit_booking/2 title" do
    defp demo_title(organizer_locale) do
      user = insert(:user, locale: organizer_locale)
      insert(:profile, user: user)

      params = %{
        meeting_params: %{
          organizer_user_id: user.id,
          duration: 30,
          date: "2026-01-10",
          time: "10:00",
          user_timezone: "UTC"
        },
        form_data: %{"name" => "Jane Doe", "email" => "jane@example.com"}
      }

      assert {:ok, meeting} = DemoOrchestrator.submit_booking(params)
      meeting.title
    end

    test "renders the title in the organiser's language" do
      assert demo_title("de") == "Termin mit Jane Doe"
    end

    test "keeps the English title for an English-speaking organiser" do
      assert demo_title("en") == "Meeting with Jane Doe"
    end
  end
end
