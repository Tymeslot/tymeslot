defmodule Tymeslot.Integrations.Calendar.PermanentRefusalTest do
  use ExUnit.Case, async: true

  @moduletag :integrations
  @moduletag :calendar

  alias Tymeslot.Integrations.Calendar.PermanentRefusal

  for reason <- [
        :forbidden,
        :method_not_allowed,
        {:unexpected_status, 400},
        {:unexpected_status, 422}
      ] do
    test "a CalDAV server's #{inspect(reason)} is a refusal for good" do
      reason = unquote(Macro.escape(reason))

      assert PermanentRefusal.mark({:error, reason}, :nextcloud) == {:error, {:refused, reason}}
    end
  end

  # Locked by another client, or too early: both pass by themselves.
  for reason <- [
        {:unexpected_status, 423},
        {:unexpected_status, 425},
        {:unexpected_status, 302},
        :server_error,
        :precondition_failed
      ] do
    test "a CalDAV server's #{inspect(reason)} is not" do
      result = {:error, unquote(Macro.escape(reason))}

      assert PermanentRefusal.mark(result, :caldav) == result
    end
  end

  test "Exchange refuses for good only with a code denying the permission" do
    denied = {:response_code, "ErrorAccessDenied"}

    assert PermanentRefusal.mark({:error, denied}, :exchange) == {:error, {:refused, denied}}

    for reason <- [
          :forbidden,
          :method_not_allowed,
          {:unexpected_status, 400},
          {:response_code, "ErrorInternalServerError"},
          {:soap_fault, "Access is denied"}
        ] do
      assert PermanentRefusal.mark({:error, reason}, :exchange) == {:error, reason}
    end
  end

  test "a provider that names its own refusals, and a success, are left alone" do
    assert PermanentRefusal.mark({:error, :forbidden}, :google) == {:error, :forbidden}
    assert PermanentRefusal.mark(:ok, :caldav) == :ok
  end

  test "keeps the message a failure came with" do
    assert PermanentRefusal.mark({:error, :forbidden, "No write access"}, :caldav) ==
             {:error, {:refused, :forbidden}, "No write access"}
  end
end
