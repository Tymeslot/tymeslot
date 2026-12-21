defmodule Tymeslot.Repo.Migrations.AddProviderToMeetingPayments do
  use Ecto.Migration

  # The payment provider a host's account, and each payment taken on it,
  # belongs to. Every row so far is Stripe's, which the default records
  # without a backfill: a constant default is kept in the catalogue, so
  # neither table is rewritten.
  #
  # The constraints close the vocabulary to the schemas' `Ecto.Enum`
  # (`Tymeslot.MeetingPayments.ProviderKey`), which raises on load for a value
  # outside its list, so a stray row would break every read of it. Every
  # existing row takes the default, which satisfies them.

  # excellent_migrations:safety-assured-for-this-file check_constraint_added
  #
  # Migrations run offline, before the app starts, so the lock a constraint
  # takes to validate existing rows blocks no live traffic.
  def change do
    alter table(:connect_accounts) do
      # excellent_migrations:safety-assured-for-next-line column_added_with_default
      add :provider, :string, null: false, default: "stripe"
    end

    alter table(:booking_payments) do
      # excellent_migrations:safety-assured-for-next-line column_added_with_default
      add :provider, :string, null: false, default: "stripe"
    end

    create constraint(:connect_accounts, :connect_accounts_provider_must_be_known,
             check: "provider IN ('stripe')"
           )

    create constraint(:booking_payments, :booking_payments_provider_must_be_known,
             check: "provider IN ('stripe')"
           )
  end
end
