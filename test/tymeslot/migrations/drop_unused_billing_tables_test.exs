defmodule Tymeslot.Migrations.DropUnusedBillingTablesTest do
  @moduledoc """
  Verifies `20261217114532_drop_unused_billing_tables` drops the two retired
  billing tables when they are empty or already gone, and refuses to drop
  either while one still holds rows, since those rows are billing records.

  The test database is migrated, so each test recreates the tables it needs
  as bare stand-ins: the migration only asks whether a table exists and
  whether it holds rows.
  """
  use Tymeslot.DataCase, async: false

  @moduletag :payments
  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_217_114_532
  @tables ["payment_transactions", "subscription_invoices"]

  test "drops both tables when they are empty" do
    Enum.each(@tables, &create_table!/1)

    MigrationRunner.replay!(@version)

    assert existing_tables() == []
  end

  test "succeeds on a database that has neither table" do
    assert existing_tables() == []

    MigrationRunner.replay!(@version)

    assert existing_tables() == []
  end

  test "drops neither table while one of them holds rows" do
    Enum.each(@tables, &create_table!/1)
    Repo.query!("INSERT INTO payment_transactions DEFAULT VALUES")

    error =
      assert_raise Ecto.MigrationError, fn -> MigrationRunner.replay!(@version) end

    assert error.message =~ "still hold rows: payment_transactions."
    assert existing_tables() == @tables
    assert Repo.query!("SELECT count(*) FROM payment_transactions").rows == [[1]]
  end

  defp create_table!(table) do
    Repo.query!("CREATE TABLE #{table} (id bigserial PRIMARY KEY)")
  end

  defp existing_tables do
    %{rows: rows} =
      Repo.query!(
        "SELECT tablename::text FROM pg_tables WHERE schemaname = 'public' AND tablename = ANY($1) ORDER BY 1",
        [@tables]
      )

    List.flatten(rows)
  end
end
