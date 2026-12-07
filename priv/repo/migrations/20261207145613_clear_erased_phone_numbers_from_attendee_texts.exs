defmodule Tymeslot.Repo.Migrations.ClearErasedPhoneNumbersFromAttendeeTexts do
  @moduledoc """
  Clears `attendee_texts` on the phone bookings whose invitee was already
  erased.

  On a booking that asks for the invitee's number, each translated copy in
  `attendee_texts` repeats it in its `"location"`. The erasure cleared the
  `location` column and left the copies, and an erased row has no
  `attendee_phone` any more, so a later erasure never matches it either.

  An erased phone booking is recognised by its kind with neither a location
  nor an attendee email left. A phone booking still standing has both, and
  one that shows the host's number keeps its location when erased.

  Rolling back is a no-op: the numbers are gone, and restoring them would
  reintroduce the defect.
  """

  use Ecto.Migration

  def up do
    # A one-shot update of the few rows matching; safe to run again.
    # excellent_migrations:safety-assured-for-next-line raw_sql_executed
    execute("""
    UPDATE meetings
    SET attendee_texts = NULL
    WHERE attendee_texts IS NOT NULL
      AND location_kind = 'phone'
      AND location IS NULL
      AND attendee_email IS NULL
    """)
  end

  def down, do: :ok
end
