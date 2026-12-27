defmodule Tymeslot.Repo.Migrations.AddAttributionToMeetingParticipantsAndSeatHolds do
  @moduledoc """
  Adds the attribution columns `meetings` has (campaign tags, referrer host,
  visitor hash) to `meeting_participants` and `seat_holds`, so each booker of
  a group meeting is credited to the visit they came from, and `booked_at` to
  `meeting_participants`, for a seat whose row is younger than its booking.

  Every column is nullable and nothing is backfilled: the attribution of the
  participants already stored was never recorded. The meeting row keeps what it
  holds of whoever opened the slot.
  """

  use Ecto.Migration

  def change do
    alter table(:meeting_participants) do
      add(:utm_source, :string)
      add(:utm_medium, :string)
      add(:utm_campaign, :string)
      add(:utm_content, :string)
      add(:utm_term, :string)
      add(:referrer_host, :string)
      add(:tracking_params, :map)
      add(:visitor_hash, :string)
      add(:booked_at, :utc_datetime)
    end

    alter table(:seat_holds) do
      add(:utm_source, :string)
      add(:utm_medium, :string)
      add(:utm_campaign, :string)
      add(:utm_content, :string)
      add(:utm_term, :string)
      add(:referrer_host, :string)
      add(:tracking_params, :map)
      add(:visitor_hash, :string)
    end
  end
end
