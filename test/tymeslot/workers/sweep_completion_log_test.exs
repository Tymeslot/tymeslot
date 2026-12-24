defmodule Tymeslot.Workers.SweepCompletionLogTest do
  @moduledoc """
  The completion line of the housekeeping sweeps: at `:info` when a run
  settled or removed something, below it when there was nothing to do, and
  never a line for merely starting.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :payments
  @moduletag sync: :logger

  import Tymeslot.Factory

  alias Tymeslot.MeetingPayments.Workers.ReconcileAwaitingPayments
  alias Tymeslot.Meetings.Workers.ExpireSeatHolds
  alias Tymeslot.StripeStub
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.DataRetentionWorker
  alias Tymeslot.Workers.ObanMaintenanceWorker

  setup do
    LogCapture.attach(logger_level: :debug, scope: :test)
    :ok
  end

  # Each line at `:info` or above as `{level, message}`.
  defp visible_lines do
    for %{level: level, msg: msg} <- LogCapture.drain(),
        level != :debug,
        do: {level, LogCapture.message_text(msg)}
  end

  test "sweeps with nothing to do write nothing at info" do
    for worker <- [
          ExpireSeatHolds,
          ReconcileAwaitingPayments,
          ObanMaintenanceWorker,
          DataRetentionWorker
        ] do
      perform_job(worker, %{})

      assert Enum.filter(visible_lines(), fn {_level, message} ->
               message =~
                 ~r/^(Starting|Oban maintenance|Retention cleanup|Pruned)|sweep complete$/
             end) == [],
             inspect(worker)
    end
  end

  test "an expired seat hold is reported" do
    meeting = insert(:group_meeting, organizer_user: insert(:user), status: :awaiting_payment)

    insert(:seat_hold,
      meeting: meeting,
      email: "payer@example.com",
      expires_at: DateTime.add(DateTime.utc_now(:second), -30, :minute)
    )

    assert {:ok, %{released: 1}} = perform_job(ExpireSeatHolds, %{})
    assert {:info, "ExpireSeatHolds sweep complete"} in visible_lines()
  end

  test "a payment looked at is reported" do
    insert(:booking_payment,
      meeting: insert(:meeting, status: :awaiting_payment),
      status: :pending,
      provider_account_id: "acct_SWEEP_LOG",
      provider_checkout_id: "cs_SWEEP_LOG",
      inserted_at: DateTime.add(DateTime.utc_now(:second), -2, :hour)
    )

    StripeStub.expect(:retrieve_checkout_session, %{
      "id" => "cs_SWEEP_LOG",
      "object" => "checkout.session",
      "status" => "open",
      "payment_status" => "unpaid"
    })

    assert {:ok, %{skipped: 1}} = perform_job(ReconcileAwaitingPayments, %{})
    assert {:info, "ReconcileAwaitingPayments sweep complete"} in visible_lines()
  end

  test "a booking released because its checkout never opened is reported" do
    insert(:meeting,
      status: :awaiting_payment,
      updated_at: DateTime.add(DateTime.utc_now(:second), -2, :hour)
    )

    assert {:ok, %{released: 1}} = perform_job(ReconcileAwaitingPayments, %{})
    assert {:info, "ReconcileAwaitingPayments sweep complete"} in visible_lines()
  end

  test "a stuck job cleaned is reported" do
    stuck_since = DateTime.add(DateTime.utc_now(), -13, :hour)

    Repo.insert!(%Oban.Job{
      state: "executing",
      attempted_at: stuck_since,
      worker: "SomeWorker",
      queue: "default",
      args: %{},
      errors: [],
      inserted_at: stuck_since
    })

    assert {:ok, %{stuck_cleaned: 1}} = perform_job(ObanMaintenanceWorker, %{})
    assert {:info, "Oban maintenance completed"} in visible_lines()
  end

  test "rows removed by the retention run are reported, by the job that removed them" do
    insert(:awaiting_verification_meeting,
      organizer_user_id: insert(:user).id,
      status: :expired
    )

    old = DateTime.add(DateTime.utc_now(:second), -400, :day)
    insert(:webhook_delivery, webhook: insert(:webhook), inserted_at: old)

    assert :ok = perform_job(DataRetentionWorker, %{"retention_days" => 60})

    assert [%{deleted_count: 1}] =
             for(
               %{level: :info, msg: msg, meta: meta} <- LogCapture.drain(),
               LogCapture.message_text(msg) == "Retention cleanup completed",
               do: meta
             )
  end
end
