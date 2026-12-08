defmodule Tymeslot.Migrations.ClearErasedPhoneNumbersFromAttendeeTextsTest do
  @moduledoc """
  Value-correctness regression for
  `20261207145613_clear_erased_phone_numbers_from_attendee_texts`, which
  removes the phone number an earlier erasure left in a booking's translated
  texts.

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

  @version 20_261_207_145_613

  @texts %{"de" => %{"meeting_type" => "Erstgespräch", "location" => "Telefon (+49 30 1234)"}}

  test "clears the copies of an erased phone booking" do
    erased =
      insert(:meeting,
        location_kind: "phone",
        location: nil,
        attendee_email: nil,
        attendee_phone: nil,
        attendee_texts: @texts
      )

    MigrationRunner.replay!(@version)

    assert Repo.get!(MeetingSchema, erased.id).attendee_texts == nil
  end

  test "keeps the copies of every other booking" do
    kept = [
      # Not erased.
      insert(:meeting,
        location_kind: "phone",
        location: "Phone call (+49 30 1234)",
        attendee_phone: "+49 30 1234",
        attendee_texts: @texts
      ),
      # Not erased, and without a location of its own.
      insert(:meeting,
        location_kind: "phone",
        location: nil,
        attendee_email: "booker@example.com",
        attendee_phone: nil,
        attendee_texts: @texts
      ),
      # Erased, showing the host's own number.
      insert(:meeting,
        location_kind: "phone",
        location: "Phone call",
        attendee_email: nil,
        attendee_texts: @texts
      ),
      # Not a phone booking.
      insert(:meeting,
        location_kind: "in_person",
        location: nil,
        attendee_email: nil,
        attendee_texts: @texts
      )
    ]

    MigrationRunner.replay!(@version)

    assert Enum.map(kept, &Repo.get!(MeetingSchema, &1.id).attendee_texts) ==
             [@texts, @texts, @texts, @texts]
  end
end
