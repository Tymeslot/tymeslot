defmodule Tymeslot.Repo.Migrations.AddGuestAddressForm do
  use Ecto.Migration

  # How guests are addressed (German Sie or du): the host's own choice on the
  # profile and the instance's default on the app_settings singleton. Both are
  # nullable and existing rows need no backfill: nil on a profile follows the
  # instance default, and nil there means each language's usual form.
  def change do
    alter table(:profiles) do
      add(:guest_address_form, :string)
    end

    alter table(:app_settings) do
      add(:booking_address_form, :string)
    end
  end
end
