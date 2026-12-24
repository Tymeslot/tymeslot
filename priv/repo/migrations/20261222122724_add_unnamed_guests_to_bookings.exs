defmodule Tymeslot.Repo.Migrations.AddUnnamedGuestsToBookings do
  @moduledoc """
  Lets a meeting type ask how many guests a booking brings instead of their
  email addresses. `guest_mode` is the host's choice, and
  `unnamed_guests` is the number a booker gave: on the meeting for a
  one-to-one booking, on the participant for a group booking's seat.

  Every existing row takes the defaults, which satisfy the constraints:
  guests by email, and none counted without one.
  """

  use Ecto.Migration

  # excellent_migrations:safety-assured-for-this-file column_added_with_default
  # excellent_migrations:safety-assured-for-this-file check_constraint_added
  #
  # The defaults are constants, which PostgreSQL 11 and later apply without
  # rewriting the table. Migrations run before the application starts, so the
  # lock each constraint takes to validate existing rows blocks no live
  # traffic.

  def change do
    alter table(:meeting_types) do
      add :guest_mode, :string, null: false, default: "email"
    end

    create constraint(:meeting_types, :meeting_types_guest_mode_known,
             check: "guest_mode IN ('email', 'number')"
           )

    for table <- [:meetings, :meeting_participants] do
      alter table(table) do
        add :unnamed_guests, :integer, null: false, default: 0
      end

      create constraint(table, :"#{table}_unnamed_guests_not_negative",
               check: "unnamed_guests >= 0"
             )
    end
  end
end
