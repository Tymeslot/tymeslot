defmodule Tymeslot.Auth.Helpers.AccountLoggingTest do
  @moduledoc false

  # async: false — LogCapture attaches a global :logger handler and lowers
  # the primary Logger level for the duration of each capture.
  use ExUnit.Case, async: false

  @moduletag :auth
  @moduletag sync: :logger

  alias Tymeslot.Auth.Helpers.AccountLogging
  alias Tymeslot.Test.LogCapture

  defp capture_at_info(fun), do: LogCapture.with_capture([logger_level: :info], fun)

  describe "log_validation_failure/4" do
    # A message under a key named `email` or `password` is blanked by the
    # metadata filter, so the field names are what the line has to carry.
    test "names the rejected fields and never their messages" do
      capture_at_info(fn ->
        AccountLogging.log_validation_failure("signup", "alice@example.com", %{
          password: "Password is required",
          email: "Enter a valid email address"
        })
      end)

      assert_receive {:captured_log,
                      %{meta: %{event: "signup_validation_failure"} = meta} = event}

      assert meta.fields == "email,password"
      refute LogCapture.dump(event) =~ "Password is required"
      refute LogCapture.dump(event) =~ "Enter a valid email address"
    end
  end

  describe "identifier masking" do
    test "masks an email identifier on log_operation_failure/4, never logging it raw" do
      capture_at_info(fn ->
        AccountLogging.log_operation_failure("authentication", "alice@example.com", :not_found)
      end)

      assert_receive {:captured_log, %{meta: meta}}
      assert meta[:identifier_masked] == "a***@example.com"
      refute inspect(meta) =~ "alice@example.com"
    end

    test "masks the email on log_user_created/2, never logging it raw" do
      capture_at_info(fn ->
        AccountLogging.log_user_created(%{id: 1, email: "bob@example.com"})
      end)

      assert_receive {:captured_log, %{meta: meta}}
      assert meta[:email_masked] == "b***@example.com"
      refute inspect(meta) =~ "bob@example.com"
    end

    test "passes an integer user id identifier through unmasked" do
      capture_at_info(fn ->
        AccountLogging.log_operation_failure("verification", 42, :verification_failed)
      end)

      assert_receive {:captured_log, %{meta: meta}}
      assert meta[:identifier_masked] == 42
    end

    test "drops a non-email binary identifier rather than logging it verbatim" do
      capture_at_info(fn ->
        AccountLogging.log_operation_failure(
          "email_verification",
          "raw-secret-token-value",
          :invalid_token
        )
      end)

      assert_receive {:captured_log, %{meta: meta}}
      assert meta[:identifier_masked] == nil
      refute inspect(meta) =~ "raw-secret-token-value"
    end
  end
end
