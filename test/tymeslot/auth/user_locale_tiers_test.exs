defmodule Tymeslot.Auth.UserLocaleTiersTest do
  @moduledoc """
  A user's saved language is their interface language, so it is limited to
  the admin locales. Not async: it puts a booking-only locale into the app
  env, which `Tymeslot.AuthTest` must never do.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :auth
  @moduletag :i18n
  @moduletag sync: :app_env

  import Tymeslot.LocaleTestHelpers

  alias Tymeslot.Auth
  alias Tymeslot.Auth.UserQueries

  setup :with_booking_only_dutch

  test "a booking-only locale cannot be an interface language" do
    user = insert(:user, locale: "de")

    assert {:error, %Ecto.Changeset{} = changeset} = Auth.update_user_locale(user, "nl")
    assert "is not a supported locale" in errors_on(changeset).locale
    assert {:ok, %{locale: "de"}} = UserQueries.get_user(user.id)
  end
end
