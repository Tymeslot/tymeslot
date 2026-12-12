Code.require_file(
  "dev_support/credo_checks/context_direction.ex",
  Path.join(__DIR__, "../../..")
)

defmodule CredoChecks.ContextDirectionTest do
  use Credo.Test.Case, async: true

  alias CredoChecks.ContextDirection

  @moduletag :dev_support

  @calendar_file "lib/tymeslot/integrations/calendar/caldav/provider.ex"

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  describe "a directory with forbidden contexts" do
    test "flags an alias of a forbidden context" do
      """
      defmodule Tymeslot.Integrations.Calendar.CalDAV.Provider do
        alias Tymeslot.Payments

        def price(meeting), do: Payments.amount(meeting)
      end
      """
      |> to_source_file(@calendar_file)
      |> run_check(ContextDirection)
      |> assert_issue(fn issue ->
        assert issue.trigger == "Tymeslot.Payments"
        assert issue.line_no == 2
      end)
    end

    test "flags a module below a forbidden context, called in full" do
      """
      defmodule Tymeslot.Integrations.Calendar.CalDAV.Provider do
        def render(answers), do: Tymeslot.CustomFields.AnswerRenderer.render(answers)
      end
      """
      |> to_source_file(@calendar_file)
      |> run_check(ContextDirection)
      |> assert_issue(fn issue -> assert issue.trigger == "Tymeslot.CustomFields" end)
    end

    test "flags a forbidden context inside a multi-alias" do
      """
      defmodule Tymeslot.Integrations.Calendar.CalDAV.Provider do
        alias Tymeslot.{Locales, Payments}
      end
      """
      |> to_source_file(@calendar_file)
      |> run_check(ContextDirection)
      |> assert_issue(fn issue -> assert issue.trigger == "Tymeslot.Payments" end)
    end

    test "reports each forbidden reference once per line" do
      """
      defmodule Tymeslot.Integrations.Calendar.CalDAV.Provider do
        alias Tymeslot.CustomFields
        alias Tymeslot.Payments
      end
      """
      |> to_source_file(@calendar_file)
      |> run_check(ContextDirection)
      |> assert_issues(fn issues -> assert length(issues) == 2 end)
    end

    test "allows contexts the rule does not name" do
      """
      defmodule Tymeslot.Integrations.Calendar.CalDAV.Provider do
        alias Tymeslot.{Locales, Meetings}
        alias Tymeslot.PaymentsLike

        def locale, do: Locales.default()
      end
      """
      |> to_source_file(@calendar_file)
      |> run_check(ContextDirection)
      |> refute_issues()
    end
  end

  describe "files the rules do not cover" do
    test "allows a forbidden context outside the directory" do
      """
      defmodule Tymeslot.Meetings.CalendarText.EventText do
        alias Tymeslot.Payments
      end
      """
      |> to_source_file("lib/tymeslot/meetings/calendar_text/event_text.ex")
      |> run_check(ContextDirection)
      |> refute_issues()
    end

    test "exempts tests" do
      """
      defmodule Tymeslot.Integrations.Calendar.ProviderTest do
        alias Tymeslot.Payments
      end
      """
      |> to_source_file("test/tymeslot/integrations/calendar/provider_test.exs")
      |> run_check(ContextDirection)
      |> refute_issues()
    end
  end

  describe "the :rules param" do
    test "replaces the built-in rules" do
      """
      defmodule Tymeslot.Emails.Template do
        alias Tymeslot.Bookings.MeetingLinks
        alias Tymeslot.Payments
      end
      """
      |> to_source_file("lib/tymeslot/emails/template.ex")
      |> run_check(ContextDirection, rules: [{"lib/tymeslot/emails/", [[:Tymeslot, :Bookings]]}])
      |> assert_issue(fn issue -> assert issue.trigger == "Tymeslot.Bookings" end)
    end
  end
end
