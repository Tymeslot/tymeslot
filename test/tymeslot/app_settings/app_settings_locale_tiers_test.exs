defmodule Tymeslot.AppSettings.AppSettingsLocaleTiersTest do
  @moduledoc """
  Each default-locale setting is validated against its own surface's tier: a
  booking-only locale can be the booking default, never the admin one.
  """

  # Not async: puts a booking-only locale into the app env.
  use Tymeslot.DataCase, async: false

  @moduletag :database
  @moduletag :i18n
  @moduletag sync: :app_env

  import Tymeslot.LocaleTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.AppSettings.AppSettingsSchema

  setup :with_booking_only_dutch

  test "the admin default refuses and the booking default accepts a booking-only locale" do
    admin = AppSettingsSchema.changeset(%AppSettingsSchema{}, %{admin_default_locale: "nl"})
    refute admin.valid?
    assert "is not a supported language" in errors_on(admin).admin_default_locale

    booking = AppSettingsSchema.changeset(%AppSettingsSchema{}, %{booking_default_locale: "nl"})

    assert booking.valid?
    assert Changeset.get_change(booking, :booking_default_locale) == "nl"
  end
end
