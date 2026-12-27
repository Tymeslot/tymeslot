defmodule Tymeslot.Migrations.ForgetChangesHeldAgainstGoogleChannelsTest do
  @moduledoc """
  `20261226082708_forget_changes_held_against_google_channels` clears the
  changes recorded as unannounced by Google push channels, and leaves those of
  Outlook subscriptions.
  """
  use Tymeslot.DataCase, async: false

  @moduletag :calendar
  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  import Tymeslot.Factory

  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_226_082_708

  test "forgets the changes of Google channels alone" do
    seen_at = ~U[2026-12-24 05:45:08Z]

    google =
      insert(:calendar_integration, provider: "google", unannounced_change_seen_at: seen_at)

    outlook =
      insert(:calendar_integration, provider: "outlook", unannounced_change_seen_at: seen_at)

    MigrationRunner.replay!(@version)

    assert Repo.reload!(google).unannounced_change_seen_at == nil
    assert Repo.reload!(outlook).unannounced_change_seen_at == seen_at
  end
end
