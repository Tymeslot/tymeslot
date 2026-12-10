defmodule Tymeslot.Migrations.AddDelegatedMailboxesToCalendarIntegrationsTest do
  @moduledoc """
  Rolls the migration back and forward over existing rows: every integration
  that predates the column reads back an empty list, and `down` restores the
  old shape.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :calendar
  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_209_172_127

  test "existing integrations read back with no other mailboxes" do
    integration = insert(:calendar_integration)

    MigrationRunner.rerun!(@version)

    assert [[[]]] =
             Repo.query!(
               "SELECT delegated_mailboxes FROM calendar_integrations WHERE id = $1",
               [integration.id]
             ).rows
  end

  test "the column refuses NULL and defaults to an empty list" do
    MigrationRunner.rerun!(@version)
    integration = insert(:calendar_integration)

    assert [[[]]] =
             Repo.query!(
               "SELECT delegated_mailboxes FROM calendar_integrations WHERE id = $1",
               [integration.id]
             ).rows

    assert_raise Postgrex.Error, ~r/not_null_violation|null value/, fn ->
      Repo.query!("UPDATE calendar_integrations SET delegated_mailboxes = NULL WHERE id = $1", [
        integration.id
      ])
    end
  end

  test "down drops the column" do
    MigrationRunner.down!(@version)

    assert [] =
             Repo.query!(
               "SELECT 1 FROM information_schema.columns WHERE table_name = 'calendar_integrations' AND column_name = 'delegated_mailboxes'"
             ).rows
  end
end
