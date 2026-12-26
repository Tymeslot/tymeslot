defmodule Tymeslot.Repo.Migrations.FileAttendeeResourceEntriesByDecodedPath do
  @moduledoc """
  Rewrites the address of the entries recorded for a CalDAV resource
  (`resource:<href>`) to the percent-decoded path of its href.

  They were recorded under the href as the cached row spelled it, and a sync can
  spell the same resource another way (`%40` for `@`, or a whole URL), after
  which the record was no longer found. The application now files and looks them
  up by the decoded path.

  Where one entry was recorded under two spellings, the one already at the
  decoded path stays, and the other is left for the daily prune.

  Rolling back is a no-op: the spelling the row had is not known any more.
  """

  use Ecto.Migration

  # One row per recorded entry of a CalDAV event whose href carries a
  # percent-encoding or a host, updated by primary key. Decoding a path has no
  # migration DSL form.
  # excellent_migrations:safety-assured-for-this-file raw_sql_executed
  # excellent_migrations:safety-assured-for-this-file operation_update

  def up do
    %{rows: rows} =
      repo().query!("""
      SELECT id, series_address FROM attendee_series_entries
      WHERE series_address LIKE 'resource:%\\%%' OR series_address LIKE 'resource:%://%'
      ORDER BY id
      """)

    for [id, "resource:" <> href] <- rows, decoded = decoded_path(href), decoded != href do
      repo().query!(
        """
        UPDATE attendee_series_entries AS e SET series_address = $2
        WHERE e.id = $1 AND NOT EXISTS (
          SELECT 1 FROM attendee_series_entries AS other
          WHERE other.calendar_integration_id = e.calendar_integration_id
            AND other.entry_uid = e.entry_uid
            AND other.series_address = $2
        )
        """,
        [id, "resource:" <> decoded]
      )
    end
  end

  def down, do: :ok

  # As the application spells it. A path whose decoded form is no text
  # PostgreSQL stores is kept as it is.
  defp decoded_path(href) do
    path =
      case URI.parse(href) do
        %URI{path: path} when is_binary(path) and path != "" -> path
        _no_path -> href
      end

    decoded = URI.decode(path)

    if String.valid?(decoded) and not String.contains?(decoded, <<0>>),
      do: decoded,
      else: path
  end
end
