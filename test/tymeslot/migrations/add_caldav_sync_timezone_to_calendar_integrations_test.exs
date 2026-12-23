defmodule Tymeslot.Migrations.AddCaldavSyncTimezoneToCalendarIntegrationsTest do
  @moduledoc """
  Value-correctness regression for
  `20261224070512_add_caldav_sync_timezone_to_calendar_integrations`: every
  CalDAV calendar is read in full by its next sync, and nothing else about an
  integration changes.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :database
  @moduletag :migrations
  @moduletag :calendar
  @moduletag sync: :migrations

  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_224_070_512

  test "forgets every sync token, and keeps the tier" do
    synced =
      insert(:calendar_integration,
        provider: "caldav",
        caldav_sync_tier: 1,
        caldav_sync_tokens: %{"/a/" => "token-a", "/b/" => "token-b"}
      )

    never_synced = insert(:calendar_integration, provider: "caldav", caldav_sync_tokens: %{})
    google = insert(:calendar_integration, provider: "google", google_sync_token: "google-token")

    MigrationRunner.rerun!(@version)

    assert %{caldav_sync_tokens: tokens, caldav_sync_tier: 1, caldav_sync_timezone: nil} =
             Repo.reload!(synced)

    assert tokens == %{}
    assert Repo.reload!(never_synced).caldav_sync_tokens == %{}
    assert Repo.reload!(google).google_sync_token == "google-token"
  end
end
