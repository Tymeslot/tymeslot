defmodule TymeslotWeb.Live.Scheduling.Handlers.BookingRefusalTest do
  @moduledoc """
  How a refused submission is logged: a refusal the booking rules give as
  designed is information, a failure of the system an error.
  """

  use ExUnit.Case, async: true

  @moduletag :scheduling
  @moduletag :unit

  alias Phoenix.LiveView.Socket
  alias Tymeslot.Test.LogCapture
  alias TymeslotWeb.Live.Scheduling.Handlers.BookingRefusal

  @moduletag :capture_log

  for reason <- [
        :changes_by_host,
        :managed_by_host,
        :part_of_package,
        :slot_taken,
        {:too_soon, 4}
      ] do
    test "#{inspect(reason)} is a refusal, not an error" do
      assert errors_logged(unquote(Macro.escape(reason))) == []
    end
  end

  for reason <- [:booking_failed, :checkout_failed, :a_reason_nobody_declared] do
    test "#{inspect(reason)} is logged as an error" do
      assert errors_logged(unquote(reason)) == ["Failed to create meeting appointment"]
    end
  end

  defp errors_logged(reason) do
    LogCapture.with_capture([scope: :test, level: :error], fn ->
      assert {:error, %Socket{assigns: %{submitting: false}}} =
               BookingRefusal.handle(%Socket{}, reason)

      assert_received {:flash, {:error, _message}}
    end)

    Enum.map(LogCapture.drain(), &LogCapture.message_text(&1.msg))
  end
end
