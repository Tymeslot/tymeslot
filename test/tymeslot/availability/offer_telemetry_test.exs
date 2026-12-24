defmodule Tymeslot.Availability.OfferTelemetryTest do
  @moduledoc """
  What computing a booking page's times reports as telemetry: one timed
  event per question a page asks, however many the answer is built from.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :availability

  import Tymeslot.AvailabilityTestHelpers

  alias Tymeslot.Availability.Offer
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks

  @stop [:tymeslot, :availability, :compute, :stop]

  setup do
    TestMocks.setup_all_mocks()
    TestMocks.stub_no_calendar_events()

    %{user: user, profile: profile} = create_bookable_profile()
    meeting_type = insert(:meeting_type, user: user, duration_minutes: 30)
    date = next_bookable_weekday()

    TelemetryCapture.attach([@stop])

    %{
      date: date,
      user: user,
      meeting_type: meeting_type,
      request: %{profile: profile, user_timezone: "Etc/UTC", meeting_type: meeting_type}
    }
  end

  describe "the entry points" do
    test "one day's times are timed as a date from the schedule", %{request: request, date: date} do
      assert {:ok, _slots} = Offer.slots_for_date(request, Date.to_iso8601(date), 30)

      assert_stopped(%{entry: :date, source: :schedule, result: :ok})
      refute_received {@stop, _ref, _measurements, _metadata}
    end

    test "a date that does not parse counts as a failed computation", %{request: request} do
      assert {:error, _reason} = Offer.slots_for_date(request, "not-a-date", 30)

      assert_stopped(%{entry: :date, source: :schedule, result: :error})
    end

    test "a range is one computation, not the week it is built from", %{
      request: request,
      date: date
    } do
      assert {:ok, _slots} = Offer.slots_for_range(request, date, Date.add(date, 6), 30)

      assert_stopped(%{entry: :range, source: :schedule, result: :ok})
      refute_received {@stop, _ref, _measurements, _metadata}
    end

    test "a range that ends before it starts is a failed range", %{request: request, date: date} do
      assert {:error, :invalid_range} =
               Offer.slots_for_range(request, date, Date.add(date, -1), 30)

      assert_stopped(%{entry: :range, source: :schedule, result: :error})
    end

    test "a week of slots with the busy periods is a week", %{request: request, date: date} do
      assert {:ok, _view} = Offer.slots_and_busy_for_range(request, date, Date.add(date, 6), 30)

      assert_stopped(%{entry: :week, source: :schedule, result: :ok})
    end

    test "the month's days are timed as days", %{request: request, date: date} do
      assert {:ok, _days} = Offer.days_in_range(request, date, Date.add(date, 6), 30)

      assert_stopped(%{entry: :days, source: :schedule, result: :ok})
    end

    test "the starts the organiser's calendar reads are timed as starts", %{
      request: request,
      date: date
    } do
      assert {:ok, _starts} = Offer.starts_in_range(request, date, Date.add(date, 6), 30)

      assert_stopped(%{entry: :starts, source: :schedule, result: :ok})
    end

    test "a fixed-date group type answers from its sessions", %{
      request: request,
      date: date,
      user: user
    } do
      type = insert(:meeting_type, user: user, fixed_dates: true, max_participants: 5)

      assert {:ok, _slots} =
               Offer.slots_for_date(%{request | meeting_type: type}, Date.to_iso8601(date), 30)

      assert_stopped(%{entry: :date, source: :sessions, result: :ok})
    end
  end

  describe "the stop event" do
    test "measures the time taken and carries only the three tags", %{
      request: request,
      date: date
    } do
      assert {:ok, _slots} = Offer.slots_for_date(request, Date.to_iso8601(date), 30)

      assert_received {@stop, _ref, %{duration: duration}, metadata}
      assert duration > 0

      assert metadata |> Map.drop([:telemetry_span_context]) |> Map.keys() |> Enum.sort() ==
               [:entry, :result, :source]
    end

    test "a computation after an earlier one finished is timed again", %{
      request: request,
      date: date
    } do
      iso = Date.to_iso8601(date)

      assert {:ok, _slots} = Offer.slots_for_date(request, iso, 30)
      assert {:ok, _slots} = Offer.slots_for_date(request, iso, 30)

      assert_stopped(%{entry: :date, source: :schedule, result: :ok})
      assert_stopped(%{entry: :date, source: :schedule, result: :ok})
    end
  end

  defp assert_stopped(expected) do
    assert_received {@stop, _ref, %{duration: _duration}, metadata}
    assert Map.drop(metadata, [:telemetry_span_context]) == expected
  end
end
