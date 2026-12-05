defmodule Tymeslot.Security.SubmitTimingTest do
  # Sets the global threshold and refutes log events.
  use ExUnit.Case, async: false

  @moduletag :security
  @moduletag :unit
  @moduletag sync: :app_env

  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Security.SubmitTiming
  alias Tymeslot.Test.LogCapture

  @shown_at ~U[2026-06-10 12:00:00.000Z]
  @client %{ip_address: "203.0.113.7", user_agent: "TestAgent/1.0"}

  setup do
    previous = Application.get_env(:tymeslot, SubmitTiming)
    Application.put_env(:tymeslot, SubmitTiming, min_ms: 1_000)
    on_exit(fn -> Application.put_env(:tymeslot, SubmitTiming, previous) end)

    LogCapture.attach()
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
    refute_receive {:captured_log, %{meta: %{event_type: "booking_submitted_too_fast"}}}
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
    Application.put_env(:tymeslot, SubmitTiming, min_ms: 0)
    assert submit_after(0, shown_at) == :ok
  end

  test "defaults to one second when unconfigured", %{shown_at: shown_at} do
    Application.delete_env(:tymeslot, SubmitTiming)

    assert submit_after(999, shown_at) == {:error, :too_fast}
    assert submit_after(1_000, shown_at) == :ok
  end
end
