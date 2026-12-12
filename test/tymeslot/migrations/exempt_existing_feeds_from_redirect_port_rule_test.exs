defmodule Tymeslot.Migrations.ExemptExistingFeedsFromRedirectPortRuleTest do
  @moduledoc """
  Rolls `20261212155758_exempt_existing_feeds_from_redirect_port_rule` back
  and forward over existing rows: every feed subscription already saved is
  exempt from the port rule on its redirects, no other integration is, and a
  subscription saved afterwards starts without the exemption.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :calendar
  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_212_155_758

  test "exempts the feed subscriptions already saved, and nothing else" do
    feed = insert(:calendar_integration, provider: "ics_url")
    caldav = insert(:calendar_integration, provider: "caldav")

    MigrationRunner.rerun!(@version)

    assert exempt?(feed.id)
    refute exempt?(caldav.id)
  end

  test "a subscription saved after the migration is held to the rule" do
    MigrationRunner.rerun!(@version)
    feed = insert(:calendar_integration, provider: "ics_url")

    refute exempt?(feed.id)
  end

  test "down drops the column" do
    MigrationRunner.down!(@version)

    assert [] =
             Repo.query!(
               "SELECT 1 FROM information_schema.columns WHERE table_name = 'calendar_integrations' AND column_name = 'redirect_port_rule_exempt'"
             ).rows
  end

  defp exempt?(id) do
    [[exempt]] =
      Repo.query!(
        "SELECT redirect_port_rule_exempt FROM calendar_integrations WHERE id = $1",
        [id]
      ).rows

    exempt
  end
end
