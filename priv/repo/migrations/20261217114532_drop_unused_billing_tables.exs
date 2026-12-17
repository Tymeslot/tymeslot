defmodule Tymeslot.Repo.Migrations.DropUnusedBillingTables do
  use Ecto.Migration

  # The platform's subscription billing left Core in v1.61.0, and nothing in
  # Core has read or written these two tables since. A deployment that keeps
  # its own billing records takes them over under its own names before this
  # migration ships, so what is left here is empty on every install.
  #
  # Dropping a table breaks a running deploy whose code still reads it; no
  # released version since the move does.
  # excellent_migrations:safety-assured-for-this-file table_dropped

  @tables ["subscription_invoices", "payment_transactions"]

  # Rows here are billing records (payments, refunds, invoices) that may have
  # to be kept for years, so a table that still holds any stops the upgrade
  # rather than being dropped with them.
  #
  # `drop_if_exists/1` drops without CASCADE: nothing is meant to depend on
  # either table, and an unexpected dependant should stop the migration rather
  # than vanish with it.
  def up do
    case Enum.filter(@tables, &holds_rows?/1) do
      [] -> Enum.each(@tables, &drop_if_exists(table(&1)))
      tables -> raise Ecto.MigrationError, refusal(tables)
    end
  end

  # Recreating the tables would bring back a schema no code uses, and would not
  # bring back any rows, so this migration is one-way.
  def down do
    raise Ecto.MigrationError,
          "irreversible migration: payment_transactions and subscription_invoices " <>
            "were dropped and are not used by any code"
  end

  defp holds_rows?(table) do
    %{rows: [[exists]]} = repo().query!("SELECT to_regclass($1) IS NOT NULL", [table])
    exists and match?(%{rows: [[true]]}, repo().query!("SELECT EXISTS (SELECT 1 FROM #{table})"))
  end

  defp refusal(tables) do
    """
    refusing to drop tables that still hold rows: #{Enum.join(tables, ", ")}. Nothing in Tymeslot reads \
    these tables any more, but the rows are billing records you may be required \
    to keep. Export them if you need them (for example \
    `pg_dump --data-only #{Enum.map_join(tables, " ", &"--table=#{&1}")}`), then \
    run `DROP TABLE #{Enum.join(tables, ", ")};` and start Tymeslot again.\
    """
  end
end
