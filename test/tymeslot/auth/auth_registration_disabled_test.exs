defmodule Tymeslot.AuthRegistrationDisabledTest do
  @moduledoc """
  Covers `Tymeslot.Auth.register_user/2` on a deployment that has closed new
  registrations.
  """

  use Tymeslot.DataCase, async: true

  import Tymeslot.ConfigTestHelpers

  @moduletag :auth

  alias Tymeslot.Auth
  alias TymeslotWeb.Helpers.ClientIP

  describe "register_user/2 — registration disabled" do
    setup do
      with_scoped_config(:tymeslot, :registration_enabled, false)
    end

    test "returns registration_disabled error when flag is off" do
      params = %{
        "email" => "new@example.com",
        "password" => "ValidPassword123!",
        "password_confirmation" => "ValidPassword123!",
        "name" => "New User",
        "terms_accepted" => "true"
      }

      assert {:error, :registration_disabled, "Registration is currently disabled."} =
               Auth.register_user(params, ClientIP.request_opts(%Plug.Conn{}))
    end
  end
end
