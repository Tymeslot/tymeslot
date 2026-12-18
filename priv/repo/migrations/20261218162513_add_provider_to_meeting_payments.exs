defmodule Tymeslot.Repo.Migrations.AddProviderToMeetingPayments do
  use Ecto.Migration

  # The payment provider a host's account, and each payment taken on it,
  # belongs to. Every row so far is Stripe's, which the default records
  # without a backfill: a constant default is kept in the catalogue, so
  # neither table is rewritten.
  def change do
    alter table(:connect_accounts) do
      # excellent_migrations:safety-assured-for-next-line column_added_with_default
      add :provider, :string, null: false, default: "stripe"
    end

    alter table(:booking_payments) do
      # excellent_migrations:safety-assured-for-next-line column_added_with_default
      add :provider, :string, null: false, default: "stripe"
    end
  end
end
