defmodule Tymeslot.Security.SubmitTimingTest do
  use ExUnit.Case, async: true

  @moduletag :security
  @moduletag :unit

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Security.SubmitTiming
  alias Tymeslot.Test.LogCapture

  @shown_at ~U[2026-06-10 12:00:00.000Z]
  @client %{ip_address: "203.0.113.7", user_agent: "TestAgent/1.0"}

  setup do
    with_scoped_config(:tymeslot, SubmitTiming, min_ms: 1_000)
    LogCapture.attach(scope: :test)
    freeze_clock(@shown_at)
    %{shown_at: SubmitTiming.start()}
  end

  defp submit_after(ms, shown_at) do
    freeze_clock(DateTime.add(@shown_at, ms, :millisecond))
    SubmitTiming.check(:booking, shown_at, @client)
  end

  test "refuses a submit sent sooner than the minimum and logs it", %{shown_at: shown_at} do
    assert submit_after(999, shown_at) == {:error, :too_fast}

    assert_receive {:captured_log, %{level: :warning, meta: meta}}
    assert meta.event_type == "booking_submitted_too_fast"
    assert meta.ip_address == "203.0.113.0/24"
    assert meta.user_agent == "TestAgent/1.0"
  end

  test "accepts a submit sent once the minimum has passed, without logging",
       %{shown_at: shown_at} do
    assert submit_after(1_000, shown_at) == :ok
    assert LogCapture.drain() == []
  end

  test "names the event after the form" do
    shown_at = SubmitTiming.start()
    assert SubmitTiming.check(:contact, shown_at, %{}) == {:error, :too_fast}

    assert_receive {:captured_log, %{meta: %{event_type: "contact_submitted_too_fast"}}}
  end

  test "does not time a form that took no reading" do
    assert SubmitTiming.check(:signup, nil, @client) == :ok
  end

  test "a minimum of 0 turns the check off", %{shown_at: shown_at} do
    with_scoped_config(:tymeslot, SubmitTiming, min_ms: 0)
    assert submit_after(0, shown_at) == :ok
  end

  test "defaults to one second when unconfigured", %{shown_at: shown_at} do
    without_scoped_config(:tymeslot, SubmitTiming)

    assert submit_after(999, shown_at) == {:error, :too_fast}
    assert submit_after(1_000, shown_at) == :ok
  end
end
