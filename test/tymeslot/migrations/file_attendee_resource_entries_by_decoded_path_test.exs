defmodule Tymeslot.Migrations.FileAttendeeResourceEntriesByDecodedPathTest do
  @moduledoc """
  Value-correctness regression for
  `20261225011835_file_attendee_resource_entries_by_decoded_path`, which files
  the entries recorded for CalDAV resources under the decoded path of their
  href, where the application looks them up.

  Driven from `priv` with `MigrationRunner.replay!/2`, since `down/0` is a
  no-op and `up/0` is safe to re-apply.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :database
  @moduletag :notifications
  @moduletag :migrations
  @moduletag sync: :migrations

  import Tymeslot.Factory

  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_225_011_835

  setup do
    %{integration: insert(:calendar_integration, provider: "caldav")}
  end

  test "decodes the path of a resource, whether spelled as a path or a URL", ctx do
    encoded = record(ctx.integration, "resource:/cal/a%40b.ics", "encoded")
    url = record(ctx.integration, "resource:https://dav.example.com/cal/c%40d.ics", "url")
    plain = record(ctx.integration, "resource:/cal/plain.ics", "plain")

    MigrationRunner.replay!(@version)

    assert address(encoded) == "resource:/cal/a@b.ics"
    assert address(url) == "resource:/cal/c@d.ics"
    assert address(plain) == "resource:/cal/plain.ics"
  end

  test "leaves the addresses of other providers alone", ctx do
    master = record(ctx.integration, "master:AAMk%3D", "master")

    MigrationRunner.replay!(@version)

    assert address(master) == "master:AAMk%3D"
  end

  test "keeps the entry already at the decoded path", ctx do
    kept = record(ctx.integration, "resource:/cal/a@b.ics", "same")
    twice = record(ctx.integration, "resource:/cal/a%40b.ics", "same")

    MigrationRunner.replay!(@version)

    assert address(kept) == "resource:/cal/a@b.ics"
    assert address(twice) == "resource:/cal/a%40b.ics"
  end

  test "keeps a path that decodes to no text PostgreSQL stores", ctx do
    latin1 = record(ctx.integration, "resource:/cal/caf%E9.ics", "latin1")
    null = record(ctx.integration, "resource:/cal/a%00b.ics", "null")

    MigrationRunner.replay!(@version)

    assert address(latin1) == "resource:/cal/caf%E9.ics"
    assert address(null) == "resource:/cal/a%00b.ics"
  end

  # Raw SQL rather than the schema: the migration safety check scans this
  # directory and reads a schema insert as a data write in a migration.
  defp record(integration, address, uid) do
    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO attendee_series_entries
          (calendar_integration_id, series_address, entry_uid, sent_sequence, inserted_at, updated_at)
        VALUES ($1, $2, $3, 1, NOW(), NOW())
        RETURNING id
        """,
        [integration.id, address, uid]
      )

    id
  end

  defp address(id) do
    %{rows: [[address]]} =
      Repo.query!("SELECT series_address FROM attendee_series_entries WHERE id = $1", [id])

    address
  end
end
