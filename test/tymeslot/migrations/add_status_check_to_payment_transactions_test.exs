defmodule Tymeslot.Migrations.AddStatusCheckToPaymentTransactionsTest do
  @moduledoc """
  Verifies `20261029105904_add_status_check_to_payment_transactions` backfills
  an out-of-vocabulary `status` to `failed`, leaves known values alone, and
  then closes the column with a CHECK constraint, so a row outside the
  vocabulary cannot be written.
  """
  use Tymeslot.DataCase, async: false

  @moduletag :payments
  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_029_105_904

  test "backfills an unknown status to failed and re-closes the constraint" do
    stray = insert_transaction!("completed")
    known = insert_transaction!("pending")

    MigrationRunner.down!(@version)
    set_raw_status!(stray, "refunded")

    MigrationRunner.up!(@version)

    assert status(stray) == "failed"
    assert status(known) == "pending"

    assert_raise Postgrex.Error, ~r/payment_transactions_status_must_be_known/, fn ->
      set_raw_status!(known, "refunded")
    end
  end

  # The table has no schema in this repository, so rows go in and out raw.
  defp insert_transaction!(status) do
    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO payment_transactions (user_id, amount, status, inserted_at, updated_at)
        VALUES ($1, 1000, $2, now(), now())
        RETURNING id
        """,
        [insert(:user).id, status]
      )

    id
  end

  defp status(id) do
    Repo.one!(from(t in "payment_transactions", where: t.id == ^id, select: t.status))
  end

  defp set_raw_status!(id, status) do
    Repo.query!("UPDATE payment_transactions SET status = $1 WHERE id = $2", [status, id])
  end
end
