defmodule Tymeslot.MeetingTypes.MeetingTypeTelemetryTest do
  @moduledoc """
  What hosts do to their meeting types, reported as telemetry: made, copied,
  switched on and off, deleted, and refused at the account's total.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :meeting_types

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.OneOffEvents
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks

  @changed [:tymeslot, :meeting_type, :changed]
  @limit [:tymeslot, :meeting_type, :limit_reached]

  setup do
    with_scoped_config(:tymeslot, feature_access_checker: Tymeslot.Features.DefaultAccessChecker)
    TelemetryCapture.attach([@changed, @limit])
    %{user: insert(:user)}
  end

  describe "created and duplicated" do
    test "a type made from the form is created, as the shape it has", %{user: user} do
      attrs = %{name: "Intro call", duration_minutes: 30, user_id: user.id}

      assert {:ok, _type} = MeetingTypes.create_meeting_type(attrs)

      assert_received {@changed, _ref, %{count: 1}, %{action: :created, shape: :one_to_one}}
      refute_received {@changed, _ref, _measurements, _metadata}
    end

    test "a type that fails validation is not reported", %{user: user} do
      assert {:error, _changeset} = MeetingTypes.create_meeting_type(%{user_id: user.id})

      refute_received {@changed, _ref, _measurements, _metadata}
    end

    test "a copy of a one-off event is duplicated and keeps its shape", %{user: user} do
      source =
        insert(:meeting_type, user: user, fixed_dates: true, one_off: true)

      assert {:ok, _copy} = MeetingTypes.duplicate_meeting_type(source)

      assert_received {@changed, _ref, %{count: 1}, %{action: :duplicated, shape: :one_off}}
      refute_received {@changed, _ref, _measurements, _metadata}
    end

    test "a package keeps the shape of its fixed dates", %{user: user} do
      source =
        insert(:meeting_type,
          user: user,
          fixed_dates: true,
          max_participants: 5,
          series_mode: :package,
          locations: [in_person_location([insert(:venue, user: user)])]
        )

      assert {:ok, _copy} = MeetingTypes.duplicate_meeting_type(source)

      assert_received {@changed, _ref, %{count: 1}, %{action: :duplicated, shape: :fixed_dates}}
      refute_received {@changed, _ref, _measurements, _metadata}
    end

    test "the default type of the onboarding is seeded, not created", %{user: user} do
      assert {:ok, _type} = MeetingTypes.create_default_meeting_type(user.id)

      assert_received {@changed, _ref, %{count: 1}, %{action: :seeded, shape: :one_to_one}}
      refute_received {@changed, _ref, _measurements, _metadata}
    end

    test "a copy is duplicated, not created", %{user: user} do
      source = insert(:meeting_type, user: user)

      assert {:ok, _copy} = MeetingTypes.duplicate_meeting_type(source)

      assert_received {@changed, _ref, %{count: 1}, %{action: :duplicated, shape: :one_to_one}}
      refute_received {@changed, _ref, _measurements, _metadata}
    end
  end

  describe "the account's total" do
    setup %{user: user} do
      with_scoped_config(:tymeslot, :account_totals, meeting_types: 1)
      %{existing: insert(:meeting_type, user: user)}
    end

    test "a type past it counts as a refusal and not as a creation", %{user: user} do
      attrs = %{name: "One too many", duration_minutes: 30, user_id: user.id}

      assert {:error, {:total_reached, :meeting_types}} = MeetingTypes.create_meeting_type(attrs)

      assert_received {@limit, _ref, %{count: 1}, %{action: :created}}
      refute_received {@changed, _ref, _measurements, _metadata}
    end

    test "a copy past it names the refused action", %{existing: existing} do
      assert {:error, {:total_reached, :meeting_types}} =
               MeetingTypes.duplicate_meeting_type(existing)

      assert_received {@limit, _ref, %{count: 1}, %{action: :duplicated}}
    end
  end

  describe "switching on and off" do
    test "switching a type off is deactivated, and back on activated", %{user: user} do
      type = insert(:meeting_type, user: user, is_active: true)

      assert {:ok, off} = MeetingTypes.toggle_meeting_type_status(type, %{is_active: false})
      assert_received {@changed, _ref, %{count: 1}, %{action: :deactivated, shape: :one_to_one}}

      assert {:ok, _on} = MeetingTypes.toggle_meeting_type_status(off, %{is_active: true})
      assert_received {@changed, _ref, %{count: 1}, %{action: :activated, shape: :one_to_one}}
    end

    test "setting a type to the status it has reports nothing", %{user: user} do
      type = insert(:meeting_type, user: user, is_active: true)

      assert {:ok, _same} = MeetingTypes.toggle_meeting_type_status(type, %{is_active: true})

      refute_received {@changed, _ref, _measurements, _metadata}
    end
  end

  describe "deleted" do
    test "reports the shape the type had, for every shape", %{user: user} do
      shapes = [
        one_to_one: [],
        group: [max_participants: 5],
        series: [
          series_mode: :recurring,
          series_frequency: :weekly,
          series_min_occurrences: 2,
          series_max_occurrences: 4
        ],
        fixed_dates: [fixed_dates: true],
        one_off: [fixed_dates: true, one_off: true, max_participants: 5]
      ]

      for {shape, attrs} <- shapes do
        type = insert(:meeting_type, [user: user] ++ attrs)

        assert {:ok, _deleted} = MeetingTypes.delete_meeting_type(type)
        assert_received {@changed, _ref, %{count: 1}, %{action: :deleted, shape: ^shape}}
      end
    end
  end

  describe "an event held once" do
    setup %{user: user} do
      TestMocks.setup_all_mocks()
      insert(:profile, user: user, timezone: "Etc/UTC")
      insert(:calendar_integration, user: user, is_active: true)
      venue = insert(:venue, user: user, name: "Main Hall")

      params = %{
        user_id: user.id,
        name: "Introduction to X",
        starts_at: Date.utc_today() |> Date.add(10) |> DateTime.new!(~T[18:00:00], "Etc/UTC"),
        duration_minutes: 90,
        max_participants: 20,
        location: {:venue, venue.id}
      }

      %{params: params}
    end

    test "is reported once, as a one-off, when its session is planned too", %{params: params} do
      assert {:ok, %{meeting_type: _type}} = OneOffEvents.create(params)

      assert_received {@changed, _ref, %{count: 1}, %{action: :created, shape: :one_off}}
      refute_received {@changed, _ref, _measurements, _metadata}
    end

    test "is not reported when nothing was made", %{params: params} do
      with_scoped_config(:tymeslot, :account_totals, meeting_types: 0)

      assert {:error, {:total_reached, :meeting_types}} = OneOffEvents.create(params)

      refute_received {@changed, _ref, _measurements, _metadata}
      assert_received {@limit, _ref, %{count: 1}, %{action: :created}}
    end
  end
end
