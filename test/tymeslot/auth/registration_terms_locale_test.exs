defmodule Tymeslot.Auth.RegistrationTermsLocaleTest do
  use Tymeslot.DataCase, async: true

  @moduletag :auth

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Auth.Registration
  alias TymeslotWeb.Helpers.ClientIP

  setup do
    with_scoped_config(:tymeslot, :enforce_legal_agreements, true)
  end

  # The refusal reaches the sign-up form in the visitor's language, with no
  # field name made up in English in front of it.
  test "refuses unaccepted terms in the visitor's language" do
    params = %{
      "email" => "terms@example.com",
      "password" => "ValidPassword123!",
      "password_confirmation" => "ValidPassword123!",
      "name" => "New User"
    }

    assert {:error, :input, message} =
             Gettext.with_locale(TymeslotWeb.Gettext, "de", fn ->
               Registration.register_user(params, ClientIP.request_opts(%Plug.Conn{}))
             end)

    assert message ==
             "Bitte korrigieren Sie die folgenden Fehler: Die Nutzungsbedingungen müssen akzeptiert werden"
  end
end
