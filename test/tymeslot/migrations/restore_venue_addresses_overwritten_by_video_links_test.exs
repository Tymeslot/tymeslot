defmodule Tymeslot.Migrations.RestoreVenueAddressesOverwrittenByVideoLinksTest do
  @moduledoc """
  Value-correctness regression for
  `20261208090811_restore_venue_addresses_overwritten_by_video_links`, which
  rebuilds the address a video room's link replaced on an in-person meeting.

  Driven from `priv` with `MigrationRunner.replay!/2`, since `down/0` is a
  no-op and `up/0` is safe to re-apply.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :database
  @moduletag :meetings
  @moduletag :migrations
  @moduletag sync: :migrations

  import Tymeslot.Factory

  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner
  alias Tymeslot.Venues

  @version 20_261_208_090_811
  @link "https://meet.example.com/room"

  defp location(meeting), do: Repo.get!(MeetingSchema, meeting.id).location

  defp overwritten(attrs) do
    insert(
      :meeting,
      Keyword.merge([location_kind: :in_person, location: @link, meeting_url: @link], attrs)
    )
  end

  test "writes each venue as a booking writes it" do
    venues =
      for description <- [
            nil,
            "",
            " \n ",
            "12 High Street",
            "Main St 1\r\n\n  2nd floor \nBerlin"
          ],
          do: insert(:venue, name: "Head office", description: description)

    meetings = Enum.map(venues, &overwritten(venue_id: &1.id))

    MigrationRunner.replay!(@version)

    assert Enum.map(meetings, &location/1) == Enum.map(venues, &Venues.display/1)

    assert meetings |> List.last() |> location() ==
             "Head office (Main St 1, 2nd floor, Berlin)"
  end

  test "leaves every other location alone" do
    venue = insert(:venue)

    kept = [
      overwritten(venue_id: venue.id, location: "Old office (1 Low Road)"),
      overwritten(venue_id: venue.id, location: "Old office", meeting_url: nil),
      overwritten(venue_id: nil),
      overwritten(venue_id: venue.id, location_kind: :video),
      overwritten(venue_id: venue.id, location_kind: :custom)
    ]

    MigrationRunner.replay!(@version)

    assert Enum.map(kept, &location/1) ==
             ["Old office (1 Low Road)", "Old office", @link, @link, @link]
  end
end
