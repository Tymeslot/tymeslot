defmodule TymeslotWeb.Dashboard.CalendarSettings.RateLimitTest do
  @moduledoc """
  Tests that the calendar settings component correctly handles rate-limit
  exhaustion for discovery and connection testing. Runs with `async: false`
  because rate-limit state lives in a shared ETS table.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :live
  @moduletag :security

  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter

  setup :setup_dashboard_user

  describe "discover_calendars rate limit" do
    test "shows error when calendar discovery rate limit is exceeded", %{conn: conn, user: user} do
      # Pre-exhaust the per-user discovery limit (30 per 10 minutes). Discovery
      # is keyed on a resolved actor, not a bare id.
      for _i <- 1..30 do
        RateLimiter.check_connection_test_rate_limit(:discovery, {:user, user.id})
      end

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      # Open the CalDAV config form via its picker option.
      view
      |> element("button[phx-click='connect_provider'][phx-value-provider='caldav']")
      |> render_click()

      # Submit the discovery form — should be rate-limited
      view
      |> form("form[phx-submit='discover_calendars']", %{
        integration: %{
          url: "https://cal.example.com",
          username: "user",
          password: "pass",
          provider: "caldav"
        }
      })
      |> render_submit()

      assert render_async(view) =~ "reached the limit"
    end
  end

  describe "test_connection rate limit" do
    test "rate limiter rejects after bucket is exhausted", %{user: user} do
      _integration = insert(:calendar_integration, user: user, is_active: true)

      # Exhaust the per-user connection test limit (20 per 10 minutes)
      for _i <- 1..20 do
        assert :ok = RateLimiter.check_connection_test_rate_limit(:caldav, {:user, user.id})
      end

      # The next call must be rejected
      assert {:error, :rate_limited, message} =
               RateLimiter.check_connection_test_rate_limit(:caldav, {:user, user.id})

      assert message =~ "reached the limit"
    end
  end

  describe "add_subscription rate limit" do
    test "a rate-limited subscription submission is refused without writing a row", %{
      conn: conn,
      user: user
    } do
      # Exhaust the per-user integration write limit (30 per 30 minutes).
      # `create_subscription_with_validation/3` charges it once the form has
      # validated and before the feed probe runs, so the refusal arrives with
      # no outbound request made.
      for _i <- 1..30 do
        assert :ok = RateLimiter.check(:integration_write, user.id)
      end

      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='connect_provider'][phx-value-provider='ics_url']")
      |> render_click()

      view
      |> form("#calendar-subscription-form", %{
        "integration" => %{
          "name" => "Work calendar",
          "url" => "https://feeds.example.com/secret-token/calendar.ics"
        }
      })
      |> render_submit()

      # The submission runs off-socket via `start_async/3`, so the refusal only
      # reaches the form once that task has settled.
      assert render_async(view) =~ "reached the limit"

      refute Repo.get_by(CalendarIntegrationSchema, user_id: user.id, provider: "ics_url")
    end

    test "a feed URL the validator rejects leaves the write budget untouched", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

      view
      |> element("button[phx-click='connect_provider'][phx-value-provider='ics_url']")
      |> render_click()

      # More submissions than the write budget holds (30 per 30 minutes), each
      # refused by the validator before anything is written or fetched.
      for _i <- 1..35 do
        view
        |> form("#calendar-subscription-form", %{
          "integration" => %{"name" => "Work calendar", "url" => "javascript:alert(1)"}
        })
        |> render_submit()

        render_async(view)
      end

      refute Repo.get_by(CalendarIntegrationSchema, user_id: user.id, provider: "ics_url")

      # The budget meters writes, and nothing above wrote anything: an organiser
      # correcting a mistyped feed URL must not be locked out by their
      # corrections.
      for _i <- 1..30 do
        assert :ok = RateLimiter.check(:integration_write, user.id)
      end

      assert {:error, :rate_limited, _message} =
               RateLimiter.check(:integration_write, user.id)
    end
  end
end
