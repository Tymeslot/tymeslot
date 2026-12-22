defmodule Tymeslot.Auth.RegistrationLogTest do
  # async: false - lowers the primary Logger level to see the info line.
  use Tymeslot.DataCase, async: false

  @moduletag :auth
  @moduletag sync: :logger

  import Tymeslot.AuthTestHelpers, only: [isolated_request_opts: 0]

  alias Tymeslot.Auth.Registration
  alias Tymeslot.Test.LogCapture

  # Sign-up runs in a LiveView process, so its lines carry no request metadata
  # to say where they came from.
  describe "register_user/2 names the client's address" do
    setup do
      %{opts: Keyword.put(isolated_request_opts(), :ip, "203.0.113.77")}
    end

    test "on the line for a created account", %{opts: opts} do
      params = %{
        "email" => "logged-signup@example.com",
        "password" => "ValidPassword123!",
        "terms_accepted" => "true"
      }

      LogCapture.with_capture([logger_level: :info, scope: :test], fn ->
        assert {:ok, _user, _message} = Registration.register_user(params, opts)
      end)

      assert LogCapture.await_log("User created successfully").meta.remote_ip == "203.0.113.0/24"
    end

    test "on the line for a form it rejects", %{opts: opts} do
      params = %{"email" => "logged-signup@example.com", "password" => "short"}

      LogCapture.with_capture([scope: :test], fn ->
        assert {:error, :input, _errors} = Registration.register_user(params, opts)
      end)

      assert LogCapture.await_log("Account input validation failed").meta.remote_ip ==
               "203.0.113.0/24"
    end
  end
end
