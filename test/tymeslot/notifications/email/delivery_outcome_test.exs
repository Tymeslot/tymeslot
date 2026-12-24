defmodule Tymeslot.Notifications.Email.DeliveryOutcomeTest do
  use ExUnit.Case, async: true

  @moduletag :emails

  import ExUnit.CaptureLog

  alias Tymeslot.Notifications.Email.DeliveryOutcome

  describe "from_error/2" do
    test "preserves :circuit_open instead of flattening it to the message" do
      assert DeliveryOutcome.from_error(:circuit_open, "Failed to send") ==
               {:error, :circuit_open}
    end

    for reason <- [:rate_limited, :no_free_slot] do
      test "preserves #{reason} for the worker's bounded snooze policy" do
        assert DeliveryOutcome.from_error(unquote(reason), "Failed to send") ==
                 {:error, unquote(reason)}
      end
    end

    test "preserves {:recipient_rejected, _} instead of flattening it to the message" do
      assert DeliveryOutcome.from_error({:recipient_rejected, "bounced"}, "Failed to send") ==
               {:error, {:recipient_rejected, "bounced"}}
    end

    test "any other reason falls back to the caller's message" do
      assert DeliveryOutcome.from_error(:some_other_reason, "Failed to send") ==
               {:error, "Failed to send"}
    end
  end

  for reason <- [:rate_limited, :no_free_slot] do
    test "#{reason} survives mixed recipient outcomes and combined handler legs" do
      outcomes = [
        {:ok, :sent},
        {:error, {:recipient_rejected, :gone}},
        {:error, "Failed"},
        {:error, unquote(reason)}
      ]

      assert DeliveryOutcome.first_actionable(outcomes) == unquote(reason)

      assert DeliveryOutcome.from_results("cancellation", [], outcomes) ==
               {:error, unquote(reason)}

      assert DeliveryOutcome.combine("cancellation", [], [:ok, {:error, unquote(reason)}]) ==
               {:error, unquote(reason)}
    end
  end

  test "the longest wait takes precedence: an open circuit, a rate limit, a sending slot" do
    slot = {:error, :no_free_slot}
    limit = {:error, :rate_limited}
    circuit = {:error, :circuit_open}

    assert DeliveryOutcome.first_actionable([slot, limit, circuit]) == :circuit_open
    assert DeliveryOutcome.first_actionable([slot, limit]) == :rate_limited
  end

  test "only failures that are all waits for a slot are logged as expected" do
    log = fn results ->
      capture_log(fn -> DeliveryOutcome.from_results("reminder", [], results) end)
    end

    refute log.([{:ok, :sent}, {:error, :no_free_slot}]) =~ "[warning]"
    assert log.([{:error, :no_free_slot}, {:error, "Failed"}]) =~ "[warning]"
  end
end
