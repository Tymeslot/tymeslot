defmodule Tymeslot.Repo.Migrations.RestoreVenueAddressesOverwrittenByVideoLinks do
  @moduledoc """
  Puts the venue back as the location of the in-person meetings whose
  location was replaced by the link of the video room attached to them.

  Such a meeting is recognised by its location being its own video link. The
  text is written as `Tymeslot.Venues.display/1` writes it, from the venue as
  it stands now: the name, with the description's lines folded to ", " in
  brackets. A place typed in by hand, or a venue deleted since, is recorded
  nowhere else and cannot be restored.

  Rolling back is a no-op: the link is still in `meeting_url`, and writing
  it over the address again would reintroduce the defect.
  """

  use Ecto.Migration

  def up do
    # A one-shot update of the few rows matching; safe to run again.
    # excellent_migrations:safety-assured-for-next-line raw_sql_executed
    execute("""
    UPDATE meetings AS m
    SET location = v.name || COALESCE(' (' || NULLIF(v.folded, '') || ')', '')
    FROM (
      SELECT
        venues.id,
        venues.name,
        (
          SELECT string_agg(btrim(line, E' \\t'), ', ' ORDER BY position)
          FROM regexp_split_to_table(venues.description, E'[\\r\\n]+')
            WITH ORDINALITY AS lines(line, position)
          WHERE btrim(line, E' \\t') <> ''
        ) AS folded
      FROM venues
    ) AS v
    WHERE m.venue_id = v.id
      AND m.location_kind = 'in_person'
      AND m.meeting_url IS NOT NULL
      AND m.location = m.meeting_url
    """)
  end

  def down, do: :ok
end
