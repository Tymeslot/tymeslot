defmodule Tymeslot.Payments.Webhooks.IdempotencyLoggingTest do
  # Lowers the global Logger level to read an info line.
  use Tymeslot.DataCase, async: false

  @moduletag :payments
  @moduletag :webhooks
  @moduletag sync: :logger

  alias Tymeslot.Payments.Webhooks.Idempotency
  alias Tymeslot.Test.LogCapture

  setup do
    LogCapture.attach(logger_level: :info, scope: :test)
  end

  test "a processed event is logged with the status its handler reported" do
    assert logged_status({:ok, :ignored}) == :ignored
    assert logged_status({:ok, :event_processed}) == :event_processed
    assert logged_status(:ok) == :ok
  end

  test "a status that is not an atom is formatted, not logged as a term" do
    assert logged_status({:ok, %{invoice: "in_1"}}) == ~s(%{invoice: "in_1"})
  end

  test "a crash is logged with the address its message quotes masked" do
    event_id = "evt_crash_#{System.unique_integer([:positive])}"

    assert_raise RuntimeError, fn ->
      Idempotency.with_idempotency(event_id, "invoice.paid", fn ->
        raise "Invalid email address: jane.doe@example.com"
      end)
    end

    %{meta: meta} = LogCapture.await_log("Stripe webhook handler crashed")
    assert meta.error == "** (RuntimeError) Invalid email address: j***@example.com"
  end

  defp logged_status(result) do
    event_id = "evt_status_#{System.unique_integer([:positive])}"

    assert {:ok, :processed} =
             Idempotency.with_idempotency(event_id, "invoice.paid", fn -> result end)

    %{meta: meta} = LogCapture.await_log("Stripe webhook event processed")
    meta.status
  end
end
