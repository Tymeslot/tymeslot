defmodule Tymeslot.Security.ValidationLogTest do
  # async: false - lowers the primary Logger level to see the debug line.
  use ExUnit.Case, async: false

  @moduletag :security
  @moduletag sync: :logger

  alias Tymeslot.Availability.InputValidation, as: AvailabilityInput
  alias Tymeslot.Availability.PolicyValidation
  alias Tymeslot.Integrations.Calendar.InputValidation, as: CalendarInput
  alias Tymeslot.Integrations.Video.InputValidation, as: VideoInput
  alias Tymeslot.MeetingTypes.InputValidation, as: MeetingTypeInput
  alias Tymeslot.Security.ValidationLog
  alias Tymeslot.Test.LogCapture

  @server "https://cal.example.com"
  @credentials %{
    "name" => "Work",
    "url" => @server,
    "username" => "jane",
    "password" => "correct-horse-battery"
  }

  describe "field_names/1" do
    test "lists the rejected fields, sorted, without their messages" do
      assert ValidationLog.field_names(%{password: "Password is required", email: "a@b.com?"}) ==
               "email,password"
    end

    test "leaves out a string key, whose text the sender chose" do
      assert ValidationLog.field_names(%{"<script>" => "too long", name: "required"}) == "name"
    end
  end

  describe "a form check writes no security event, and a debug line only when it fails" do
    test "meeting type form" do
      valid = %{"name" => "Intro call", "duration" => "30", "icon" => "none"}

      assert_quiet(fn -> MeetingTypeInput.validate_meeting_type_form(valid) end)

      assert_debug_line(:meeting_type_form, "name", fn ->
        MeetingTypeInput.validate_meeting_type_form(%{valid | "name" => ""})
      end)
    end

    test "participant limit, checked on its own as the editor does" do
      assert_quiet(fn -> MeetingTypeInput.validate_field(:max_participants, "5", %{}) end)

      assert {{:error, %{max_participants: _message}}, []} =
               run(fn -> MeetingTypeInput.validate_field(:max_participants, "lots", %{}) end)
    end

    test "working hours" do
      assert_quiet(fn ->
        AvailabilityInput.validate_day_hours(%{"start" => "09:00", "end" => "17:00"})
      end)

      assert_debug_line(:day_hours, "end_time,start_time", fn ->
        AvailabilityInput.validate_day_hours(%{"start" => "17:00", "end" => "09:00"})
      end)
    end

    test "break" do
      assert_quiet(fn ->
        AvailabilityInput.validate_break_input(%{"start" => "12:00", "end" => "13:00"})
      end)

      assert_debug_line(:break, "start_time", fn ->
        AvailabilityInput.validate_break_input(%{"start" => "noon", "end" => "13:00"})
      end)
    end

    test "quick break" do
      assert_quiet(fn ->
        AvailabilityInput.validate_quick_break_input(%{"start" => "12:00", "duration" => "30"})
      end)

      assert_debug_line(:quick_break, "duration", fn ->
        AvailabilityInput.validate_quick_break_input(%{"start" => "12:00", "duration" => "0"})
      end)
    end

    test "day selection" do
      assert_quiet(fn -> AvailabilityInput.validate_day_selections("1,2") end)

      assert_debug_line(:day_selections, "day_selections", fn ->
        AvailabilityInput.validate_day_selections("monday")
      end)
    end

    test "booking policy" do
      assert_quiet(fn -> PolicyValidation.validate(:advance_booking_days, "30") end)

      assert_debug_line(:booking_policy, "advance_booking_days", fn ->
        PolicyValidation.validate(:advance_booking_days, "soon")
      end)
    end

    test "calendar connection" do
      assert_quiet(fn -> CalendarInput.validate_calendar_integration_form(@credentials) end)

      assert_debug_line(:calendar_integration_form, "name", fn ->
        CalendarInput.validate_calendar_integration_form(%{@credentials | "name" => ""})
      end)
    end

    test "Exchange connection" do
      valid = Map.put(@credentials, "mailbox", "jane@example.com")

      assert_quiet(fn -> CalendarInput.validate_exchange_form(valid, []) end)

      assert_debug_line(:exchange_integration_form, "mailbox", fn ->
        CalendarInput.validate_exchange_form(%{valid | "mailbox" => ""}, [])
      end)
    end

    test "calendar subscription" do
      assert_quiet(fn ->
        CalendarInput.validate_ics_subscription_form(%{
          "name" => "Holidays",
          "url" => "https://cal.example.com/feed.ics"
        })
      end)

      assert_debug_line(:calendar_subscription_form, "url", fn ->
        CalendarInput.validate_ics_subscription_form(%{"name" => "Holidays", "url" => ""})
      end)
    end

    test "calendar discovery" do
      assert_quiet(fn -> CalendarInput.validate_calendar_discovery(@credentials, []) end)

      assert_debug_line(:calendar_discovery, "username", fn ->
        CalendarInput.validate_calendar_discovery(%{@credentials | "username" => ""}, [])
      end)
    end

    test "video connections" do
      secret = "0123456789abcdef"

      forms = [
        {:mirotalk_form, "mirotalk", %{"api_key" => secret, "base_url" => @server}},
        {:custom_video_form, "custom", %{"custom_meeting_url" => "#{@server}/room"}},
        {:kmeet_form, "kmeet", %{}},
        {:jitsi_form, "jitsi", %{"base_url" => @server}},
        {:nextcloud_talk_form, "nextcloud_talk", %{"base_url" => @server}},
        {:whereby_form, "whereby", %{"api_key" => secret}}
      ]

      for {form, provider, fields} <- forms do
        params = Map.merge(%{"provider" => provider, "name" => "Video"}, fields)

        assert_quiet(fn -> VideoInput.validate_video_integration_form(params) end)

        assert_debug_line(form, "name", fn ->
          VideoInput.validate_video_integration_form(%{params | "name" => ""})
        end)
      end
    end
  end

  defp assert_quiet(check), do: assert({{:ok, _value}, []} = run(check))

  defp assert_debug_line(form, fields, check) do
    assert {{:error, _errors}, [line]} = run(check)
    assert %{level: :debug, meta: %{form: ^form, fields: ^fields}} = line
  end

  # The check's result, with every security event and validation line it wrote.
  defp run(check) do
    result = LogCapture.with_capture([logger_level: :debug, scope: :test], check)

    lines =
      Enum.filter(LogCapture.drain(), fn %{msg: msg} ->
        LogCapture.message_text(msg) in ["Security event", "Form validation failed"]
      end)

    {result, lines}
  end
end
