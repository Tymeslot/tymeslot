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

  describe "a context forbidden as exactly one module" do
    @video_file "lib/tymeslot/integrations/video/rooms.ex"
    @shared_file "lib/tymeslot/integrations/shared/reauth_handling.ex"

    test "flags the video context named from inside its own directory" do
      """
      defmodule Tymeslot.Integrations.Video.Rooms do
        alias Tymeslot.Integrations.Video

        def fetch(id, user_id), do: Video.fetch_integration_for_user(id, user_id)
      end
      """
      |> to_source_file(@video_file)
      |> run_check(ContextDirection)
      |> assert_issue(fn issue ->
        assert issue.trigger == "Tymeslot.Integrations.Video"
        assert issue.line_no == 2
      end)
    end

    test "flags the video context inside a multi-alias" do
      """
      defmodule Tymeslot.Integrations.Video.Rooms do
        alias Tymeslot.Integrations.{Shared, Video}
      end
      """
      |> to_source_file(@video_file)
      |> run_check(ContextDirection)
      |> assert_issue(fn issue -> assert issue.trigger == "Tymeslot.Integrations.Video" end)
    end

    test "allows the modules below the video context" do
      """
      defmodule Tymeslot.Integrations.Video.Rooms do
        alias Tymeslot.Integrations.Video.IntegrationLookup
        alias Tymeslot.Integrations.Video.{VideoIntegrationQueries, VideoIntegrationSchema}

        def fetch(id, user_id), do: IntegrationLookup.fetch_integration_for_user(id, user_id)
      end
      """
      |> to_source_file(@video_file)
      |> run_check(ContextDirection)
      |> refute_issues()
    end

    test "flags either context named from the shared layer" do
      """
      defmodule Tymeslot.Integrations.Shared.ReauthHandling do
        alias Tymeslot.Integrations.Calendar.{CalendarIntegrationQueries, Management}
        alias Tymeslot.Integrations.Video
      end
      """
      |> to_source_file(@shared_file)
      |> run_check(ContextDirection)
      |> assert_issues(fn issues ->
        assert issues |> Enum.map(& &1.trigger) |> Enum.sort() == [
                 "Tymeslot.Integrations.Calendar.Management",
                 "Tymeslot.Integrations.Video"
               ]
      end)
    end

    test "allows the shared layer the queries and schemas below the contexts" do
      """
      defmodule Tymeslot.Integrations.Shared.IntegrationTypes do
        alias Tymeslot.Integrations.Calendar.{CalendarIntegrationQueries, CalendarIntegrationSchema}
        alias Tymeslot.Integrations.Video.{VideoIntegrationQueries, VideoIntegrationSchema}
      end
      """
      |> to_source_file(@shared_file)
      |> run_check(ContextDirection)
      |> refute_issues()
    end
  end

  describe "the video schema and provider config below the providers" do
    @below_providers [
      "lib/tymeslot/integrations/video/video_integration_schema.ex",
      "lib/tymeslot/integrations/video/provider_config.ex"
    ]

    test "flags a provider or the registry named from either" do
      for file <- @below_providers, module <- ["TeamsProvider", "ProviderRegistry"] do
        """
        defmodule Tymeslot.Integrations.Video.Example do
          alias Tymeslot.Integrations.Video.Providers.#{module}
        end
        """
        |> to_source_file(file)
        |> run_check(ContextDirection)
        |> assert_issue(fn issue ->
          assert issue.trigger == "Tymeslot.Integrations.Video.Providers"
        end)
      end
    end

    test "allows the rest of the video integration to name the registry" do
      """
      defmodule Tymeslot.Integrations.Video.Rooms do
        alias Tymeslot.Integrations.Video.Providers.ProviderRegistry
      end
      """
      |> to_source_file("lib/tymeslot/integrations/video/rooms.ex")
      |> run_check(ContextDirection)
      |> refute_issues()
    end
  end

  describe "the booking and translation layers" do
    test "flags Bookings named from emails and notifications" do
      for path <- [
            "lib/tymeslot/emails/templates/booking_request_received.ex",
            "lib/tymeslot/notifications/guest_notifications.ex"
          ] do
        """
        defmodule Tymeslot.Emails.Template do
          alias Tymeslot.Bookings.Policy
        end
        """
        |> to_source_file(path)
        |> run_check(ContextDirection)
        |> assert_issue(fn issue -> assert issue.trigger == "Tymeslot.Bookings" end)
      end
    end

    test "allows emails and notifications to name Meetings" do
      """
      defmodule Tymeslot.Notifications.GuestNotifications do
        alias Tymeslot.Meetings.{AttendeeView, MeetingLinks}
      end
      """
      |> to_source_file("lib/tymeslot/notifications/guest_notifications.ex")
      |> run_check(ContextDirection)
      |> refute_issues()
    end

    test "flags Notifications named from emails" do
      """
      defmodule Tymeslot.Emails.EmailScheduler.SeatScheduler do
        alias Tymeslot.Notifications.Events.Seats
        Tymeslot.Notifications.EmailActions.names()
      end
      """
      |> to_source_file("lib/tymeslot/emails/email_scheduler/seat_scheduler.ex")
      |> run_check(ContextDirection)
      |> assert_issues(fn issues ->
        assert Enum.map(issues, & &1.trigger) == [
                 "Tymeslot.Notifications",
                 "Tymeslot.Notifications"
               ]
      end)
    end

    test "allows notifications to name Emails" do
      """
      defmodule Tymeslot.Notifications.EmailHandlers do
        alias Tymeslot.Emails.EmailScheduler
      end
      """
      |> to_source_file("lib/tymeslot/notifications/email_handlers.ex")
      |> run_check(ContextDirection)
      |> refute_issues()
    end

    test "flags Bookings and Meetings named from content translations" do
      """
      defmodule Tymeslot.ContentTranslations.AttendeeTexts do
        alias Tymeslot.Bookings.Policy
        alias Tymeslot.Meetings.BookingTitle
        alias Tymeslot.MeetingTypes
      end
      """
      |> to_source_file("lib/tymeslot/content_translations/attendee_texts.ex")
      |> run_check(ContextDirection)
      |> assert_issues(fn issues ->
        assert issues |> Enum.map(& &1.trigger) |> Enum.sort() == [
                 "Tymeslot.Bookings",
                 "Tymeslot.Meetings"
               ]
      end)
    end
  end

  describe "the dashboard grid" do
    test "flags the grid named from the calendar integration and Meetings" do
      for path <- [
            "lib/tymeslot/integrations/calendar/exchange/stand_in_queries.ex",
            "lib/tymeslot/meetings/attendee_notifications/series_identity.ex"
          ] do
        """
        defmodule Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity do
          alias Tymeslot.CalendarGrid.Occurrence
        end
        """
        |> to_source_file(path)
        |> run_check(ContextDirection)
        |> assert_issue(fn issue -> assert issue.trigger == "Tymeslot.CalendarGrid" end)
      end
    end

    test "allows docs and comments to name the grid" do
      ~S'''
      defmodule Tymeslot.Meetings.AttendeeNotifications.SeriesEntries do
        @moduledoc """
        Written by a whole-series edit (`Tymeslot.CalendarGrid.SeriesEdit`).
        """

        # The grid's write (`Tymeslot.CalendarGrid.EventEdit`) calls this.
        def entries, do: []
      end
      '''
      |> to_source_file("lib/tymeslot/meetings/attendee_notifications/series_entries.ex")
      |> run_check(ContextDirection)
      |> refute_issues()
    end
  end

  describe "the calendar code below its context" do
    @runtime_file "lib/tymeslot/integrations/calendar/runtime/client_manager.ex"

    test "flags Management named from the runtime and the selection" do
      for file <- [@runtime_file, "lib/tymeslot/integrations/calendar/selection.ex"] do
        """
        defmodule Tymeslot.Integrations.Calendar.Runtime.ClientManager do
          alias Tymeslot.Integrations.Calendar.Management

          def fetch(id, user_id), do: Management.fetch_integration_for_user(id, user_id)
        end
        """
        |> to_source_file(file)
        |> run_check(ContextDirection)
        |> assert_issue(fn issue ->
          assert issue.trigger == "Tymeslot.Integrations.Calendar.Management"
          assert issue.line_no == 2
        end)
      end
    end

    test "allows the lookup and writes modules" do
      """
      defmodule Tymeslot.Integrations.Calendar.Runtime.ClientManager do
        alias Tymeslot.Integrations.Calendar.{IntegrationLookup, IntegrationWrites}
      end
      """
      |> to_source_file(@runtime_file)
      |> run_check(ContextDirection)
      |> refute_issues()
    end

    test "allows the calendar code above it to name Management" do
      """
      defmodule Tymeslot.Integrations.Calendar.OwnerActions do
        alias Tymeslot.Integrations.Calendar.Management
      end
      """
      |> to_source_file("lib/tymeslot/integrations/calendar/owner_actions.ex")
      |> run_check(ContextDirection)
      |> refute_issues()
    end
  end

  describe "the calendar facade below its context" do
    @facade "Tymeslot.Integrations.Calendar"

    test "flags the facade named from the low-level calendar code and the shared layer" do
      for file <- [
            @runtime_file,
            "lib/tymeslot/integrations/calendar/caldav/base.ex",
            "lib/tymeslot/integrations/calendar/shared/event_search.ex",
            "lib/tymeslot/integrations/calendar/auth/tokens.ex",
            "lib/tymeslot/integrations/calendar/selection.ex",
            "lib/tymeslot/integrations/calendar/blocking.ex",
            "lib/tymeslot/integrations/calendar/primary_election.ex",
            "lib/tymeslot/integrations/calendar/integration_lookup.ex",
            "lib/tymeslot/integrations/calendar/integration_writes.ex",
            "lib/tymeslot/integrations/shared/reauth_handling.ex"
          ] do
        """
        defmodule Tymeslot.Integrations.Example do
          alias Tymeslot.Integrations.Calendar

          def list(user_id), do: Calendar.list_integrations(user_id)
        end
        """
        |> to_source_file(file)
        |> run_check(ContextDirection)
        |> assert_issue(fn issue ->
          assert issue.trigger == @facade
          assert issue.line_no == 2
        end)
      end
    end

    test "flags the facade inside a multi-alias" do
      """
      defmodule Tymeslot.Integrations.Shared.ReauthHandling do
        alias Tymeslot.Integrations.{Calendar, Shared}
      end
      """
      |> to_source_file("lib/tymeslot/integrations/shared/reauth_handling.ex")
      |> run_check(ContextDirection)
      |> assert_issue(fn issue -> assert issue.trigger == @facade end)
    end

    test "allows the modules below the facade" do
      """
      defmodule Tymeslot.Integrations.Calendar.Runtime.ClientManager do
        alias Tymeslot.Integrations.Calendar.Providers.ProviderAdapter
        alias Tymeslot.Integrations.Calendar.{CalendarIntegrationQueries, Primary}

        def adapter, do: ProviderAdapter
      end
      """
      |> to_source_file(@runtime_file)
      |> run_check(ContextDirection)
      |> refute_issues()
    end

    test "allows the calendar code above the low-level modules to name the facade" do
      """
      defmodule Tymeslot.Integrations.Calendar.OwnerActions do
        alias Tymeslot.Integrations.Calendar
      end
      """
      |> to_source_file("lib/tymeslot/integrations/calendar/owner_actions.ex")
      |> run_check(ContextDirection)
      |> refute_issues()
    end
  end

  describe "aliases the file declares" do
    test "flags a forbidden module reached through a short alias" do
      """
      defmodule Tymeslot.Integrations.Calendar.Runtime.ClientManager do
        alias Tymeslot.Integrations

        def fetch(id, user_id),
          do: Integrations.Calendar.Management.fetch_integration_for_user(id, user_id)
      end
      """
      |> to_source_file(@runtime_file)
      |> run_check(ContextDirection)
      |> assert_issue(fn issue ->
        assert issue.trigger == "Tymeslot.Integrations.Calendar.Management"
        assert issue.line_no == 5
      end)
    end

    test "flags a forbidden module reached through an alias given with :as" do
      """
      defmodule Tymeslot.Integrations.Calendar.Runtime.ClientManager do
        alias Tymeslot.Integrations, as: Int

        def fetch(id, user_id), do: Int.Calendar.Management.fetch_integration_for_user(id, user_id)
      end
      """
      |> to_source_file(@runtime_file)
      |> run_check(ContextDirection)
      |> assert_issue(fn issue ->
        assert issue.trigger == "Tymeslot.Integrations.Calendar.Management"
        assert issue.line_no == 4
      end)
    end

    test "flags a forbidden module reached through a multi-alias" do
      """
      defmodule Tymeslot.Integrations.Calendar.Runtime.ClientManager do
        alias Tymeslot.{Integrations, Locales}

        def fetch(id, user_id), do: Integrations.Calendar.Management.fetch(id, user_id)
      end
      """
      |> to_source_file(@runtime_file)
      |> run_check(ContextDirection)
      |> assert_issue(fn issue ->
        assert issue.trigger == "Tymeslot.Integrations.Calendar.Management"
        assert issue.line_no == 4
      end)
    end

    test "flags an alias declared against an earlier alias" do
      """
      defmodule Tymeslot.Integrations.Calendar.Runtime.ClientManager do
        alias Tymeslot.Integrations
        alias Integrations.Calendar
      end
      """
      |> to_source_file(@runtime_file)
      |> run_check(ContextDirection)
      |> assert_issue(fn issue ->
        assert issue.trigger == "Tymeslot.Integrations.Calendar"
        assert issue.line_no == 3
      end)
    end

    test "flags a forbidden module inside a multi-alias whose base is an alias" do
      """
      defmodule Tymeslot.Integrations.Calendar.Runtime.ClientManager do
        alias Tymeslot.Integrations
        alias Integrations.Calendar.{Management, Primary}
      end
      """
      |> to_source_file(@runtime_file)
      |> run_check(ContextDirection)
      |> assert_issue(fn issue ->
        assert issue.trigger == "Tymeslot.Integrations.Calendar.Management"
        assert issue.line_no == 3
      end)
    end

    test "reports a forbidden alias once, not at each use" do
      """
      defmodule Tymeslot.Integrations.Calendar.Runtime.ClientManager do
        alias Tymeslot.Integrations.Calendar
        alias Tymeslot.Payments, as: Pay

        def fetch(id), do: Calendar.Management.fetch(id) && Pay.amount(id) && Calendar.list(id)
      end
      """
      |> to_source_file(@runtime_file)
      |> run_check(ContextDirection)
      |> assert_issues(fn issues ->
        assert issues |> Enum.map(&{&1.line_no, &1.trigger}) |> Enum.sort() == [
                 {2, "Tymeslot.Integrations.Calendar"},
                 {3, "Tymeslot.Payments"}
               ]
      end)
    end

    test "allows a short name that the file does not alias to a forbidden module" do
      """
      defmodule Tymeslot.Integrations.Calendar.Runtime.ClientManager do
        def now(tz), do: Calendar.ISO.day_of_week(2026, 1, 1, :monday) + tz
        def mgmt, do: Management.run()
      end
      """
      |> to_source_file(@runtime_file)
      |> run_check(ContextDirection)
      |> refute_issues()
    end

    test "allows a short name aliased to a module that is not forbidden" do
      """
      defmodule Tymeslot.Integrations.Calendar.Runtime.ClientManager do
        alias Tymeslot.Integrations.Calendar.Primary
        alias Tymeslot.Integrations.Calendar.Providers, as: Registry

        def primary(id), do: Primary.get(id) && Registry.ProviderRegistry.list_providers()
      end
      """
      |> to_source_file(@runtime_file)
      |> run_check(ContextDirection)
      |> refute_issues()
    end
  end

  describe "the health check orchestrator" do
    test "flags HealthCheck named from either integration context" do
      for file <- [
            "lib/tymeslot/integrations/calendar/domain/management.ex",
            "lib/tymeslot/integrations/video/update.ex",
            "lib/tymeslot/integrations/video.ex"
          ] do
        """
        defmodule Tymeslot.Integrations.Example do
          alias Tymeslot.Integrations.HealthCheck
        end
        """
        |> to_source_file(file)
        |> run_check(ContextDirection)
        |> assert_issue(fn issue ->
          assert issue.trigger == "Tymeslot.Integrations.HealthCheck"
        end)
      end
    end

    test "flags the assessor named from either integration context" do
      for file <- [
            "lib/tymeslot/integrations/calendar/domain/management.ex",
            "lib/tymeslot/integrations/video/update.ex",
            "lib/tymeslot/integrations/video.ex"
          ] do
        """
        defmodule Tymeslot.Integrations.Example do
          alias Tymeslot.Integrations.HealthCheck.Assessor

          def probe(type, integration), do: Assessor.assess(type, integration)
        end
        """
        |> to_source_file(file)
        |> run_check(ContextDirection)
        |> assert_issue(fn issue ->
          assert issue.trigger == "Tymeslot.Integrations.HealthCheck.Assessor"
          assert issue.line_no == 2
        end)
      end
    end

    test "flags the assessor reached through the HealthCheck alias" do
      """
      defmodule Tymeslot.Integrations.Video.Update do
        alias Tymeslot.Integrations.HealthCheck.{Attention, Assessor}
      end
      """
      |> to_source_file("lib/tymeslot/integrations/video/update.ex")
      |> run_check(ContextDirection)
      |> assert_issue(fn issue ->
        assert issue.trigger == "Tymeslot.Integrations.HealthCheck.Assessor"
      end)
    end

    test "allows the modules below HealthCheck" do
      """
      defmodule Tymeslot.Integrations.Video do
        alias Tymeslot.Integrations.HealthCheck.{Attention, UserRecovery}
      end
      """
      |> to_source_file("lib/tymeslot/integrations/video.ex")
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
        alias Tymeslot.Bookings.Policy
        alias Tymeslot.Payments
      end
      """
      |> to_source_file("lib/tymeslot/emails/template.ex")
      |> run_check(ContextDirection, rules: [{"lib/tymeslot/emails/", [[:Tymeslot, :Bookings]]}])
      |> assert_issue(fn issue -> assert issue.trigger == "Tymeslot.Bookings" end)
    end
  end
end
