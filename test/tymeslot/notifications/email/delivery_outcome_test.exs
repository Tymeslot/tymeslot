defmodule Tymeslot.Notifications.Email.DeliveryOutcomeTest do
  use ExUnit.Case, async: true

  @moduletag :emails

  alias Tymeslot.Notifications.Email.DeliveryOutcome
  alias Tymeslot.Test.LogCapture

  describe "from_error/2" do
    test "preserves :circuit_open instead of flattening it to the message" do
      assert DeliveryOutcome.from_error(:circuit_open, "Failed to send") ==
               {:error, :circuit_open}
    end

    for reason <- [:oauth_client_rejected, :rate_limited, :no_free_slot] do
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

  for reason <- [:oauth_client_rejected, :rate_limited, :no_free_slot] do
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

  test "waits take precedence in order: an open circuit, a refused app, a rate limit, a slot" do
    slot = {:error, :no_free_slot}
    limit = {:error, :rate_limited}
    app = {:error, :oauth_client_rejected}
    circuit = {:error, :circuit_open}

    assert DeliveryOutcome.first_actionable([slot, limit, app, circuit]) == :circuit_open
    assert DeliveryOutcome.first_actionable([slot, limit, app]) == :oauth_client_rejected
    assert DeliveryOutcome.first_actionable([slot, limit]) == :rate_limited
  end

  describe "from_guest_results/3" do
    test "is done once every guest was reached or refused, however the refusal was put" do
      results = [
        {:ok, :sent},
        :ok,
        {:error, {:recipient_rejected, "550 5.1.1"}},
        {:error, :recipient_refused},
        {:error, {400, %{"errors" => [%{"field" => "personalizations.0.to.0.email"}]}}},
        {:error, {:send, {:permanent_failure, ~c"relay", "552 5.2.2 Mailbox full"}}}
      ]

      assert DeliveryOutcome.from_guest_results("reminder", [], results) == :ok
    end

    test "counts the guests still to be reached, and keeps a wait" do
      refused = {:error, :recipient_refused}
      failed = {:error, {500, %{"message" => "failed to queue messages"}}}

      assert DeliveryOutcome.from_guest_results("reminder", [], [refused, failed, failed]) ==
               {:error, {:guest_emails_failed, 2}}

      # A full mailbox the relay only puts off for now.
      assert DeliveryOutcome.from_guest_results("reminder", [], [failed, {:error, :rate_limited}]) ==
               {:error, :rate_limited}
    end
  end

  test "guests are reported as all that is left only when nobody else can still be reached" do
    guests = {:error, {:guest_emails_failed, 1}}
    rejected = {:error, {:recipient_rejected, "550 5.1.1"}}

    assert DeliveryOutcome.combine("reminder", [], [:ok, guests]) == guests
    assert DeliveryOutcome.combine("reminder", [], [rejected, guests]) == guests

    assert DeliveryOutcome.combine("reminder", [], [guests, guests]) ==
             {:error, {:guest_emails_failed, 2}}

    assert DeliveryOutcome.combine("reminder", [], [{:error, "Failed"}, guests]) ==
             {:error, "Failed to send reminder emails"}

    assert DeliveryOutcome.combine("reminder", [], [guests, {:error, :circuit_open}]) ==
             {:error, :circuit_open}
  end

  test "only failures that are all waits for a slot are logged as expected" do
    LogCapture.attach(scope: :test, level: :warning)

    DeliveryOutcome.from_results("reminder", [], [{:ok, :sent}, {:error, :no_free_slot}])
    assert LogCapture.drain() == []

    DeliveryOutcome.from_results("reminder", [], [{:error, :no_free_slot}, {:error, "Failed"}])
    assert [%{level: :warning}] = LogCapture.drain()
  end
end
