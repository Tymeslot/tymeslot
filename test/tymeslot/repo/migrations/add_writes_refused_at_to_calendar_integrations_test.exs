defmodule Tymeslot.Repo.Migrations.AddWritesRefusedAtToCalendarIntegrationsTest do
  @moduledoc """
  Drives `20261224121359_add_writes_refused_at_to_calendar_integrations` itself: a
  Google or Outlook integration already flagged for a refused booking is
  recorded as such, and no other integration is.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :database
  @moduletag :migrations
  @moduletag :calendar
  @moduletag sync: :migrations

  alias Tymeslot.Test.MigrationRunner

  @version 20_261_224_121_359

  test "records the refusal of the integrations flagged for one, and of no other" do
    refused = [needs_reauth: true, reauth_cause: :write_unauthorized]
    flagged_at = ~U[2026-12-20 10:00:00Z]

    google =
      insert(
        :calendar_integration,
        [provider: "google", reauth_flagged_at: flagged_at] ++ refused
      )

    undated = insert(:calendar_integration, [provider: "outlook"] ++ refused)

    others = [
      insert(:calendar_integration, [provider: "caldav"] ++ refused),
      insert(:calendar_integration,
        provider: "google",
        needs_reauth: true,
        reauth_cause: :rejected_credentials
      ),
      insert(:calendar_integration, provider: "google", needs_reauth: true),
      insert(:calendar_integration, provider: "google")
    ]

    MigrationRunner.rerun!(@version)

    assert Repo.reload!(google).writes_refused_at == flagged_at
    assert %DateTime{} = Repo.reload!(undated).writes_refused_at
    assert Enum.map(others, &Repo.reload!(&1).writes_refused_at) == [nil, nil, nil, nil]
  end
end
