defmodule Tymeslot.Migrations.AddProviderToMeetingPaymentsTest do
  @moduledoc """
  Verifies `20261218162513_add_provider_to_meeting_payments`: accounts and
  payments from before it read as Stripe's, and neither table takes a
  provider Tymeslot does not know.
  """
  use Tymeslot.DataCase, async: false

  @moduletag :payments
  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  alias Ecto.UUID
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.ConnectAccountSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_218_162_513

  test "an existing account reads as Stripe's, and no unknown provider is taken" do
    MigrationRunner.down!(@version)
    id = UUID.generate()

    Repo.query!(
      """
      INSERT INTO connect_accounts (id, stripe_account_id, status, inserted_at, updated_at)
      VALUES ($1, 'acct_old', 'active', $2, $2)
      """,
      [UUID.dump!(id), DateTime.utc_now(:second)]
    )

    MigrationRunner.up!(@version)

    assert Repo.get!(ConnectAccountSchema, id).provider == :stripe

    assert_raise Postgrex.Error, ~r/connect_accounts_provider_must_be_known/, fn ->
      Repo.query!("UPDATE connect_accounts SET provider = 'other'")
    end
  end

  test "an existing payment reads as Stripe's, and no unknown provider is taken" do
    MigrationRunner.down!(@version)
    id = UUID.generate()

    Repo.query!(
      """
      INSERT INTO booking_payments
        (id, stripe_account_id, host_user_id, host_email, meeting_type_name,
         amount_cents, currency, application_fee_cents, status, refunded_amount_cents,
         inserted_at, updated_at)
      VALUES ($1, 'acct_old', 1, 'h@x.test', 'Consult', 5000, 'eur', 25, 'pending', 0, $2, $2)
      """,
      [UUID.dump!(id), DateTime.utc_now(:second)]
    )

    MigrationRunner.up!(@version)

    assert Repo.get!(BookingPaymentSchema, id).provider == :stripe

    assert_raise Postgrex.Error, ~r/booking_payments_provider_must_be_known/, fn ->
      Repo.query!("UPDATE booking_payments SET provider = 'other'")
    end
  end
end
