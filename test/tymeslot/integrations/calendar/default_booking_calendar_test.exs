defmodule Tymeslot.Integrations.Calendar.DefaultBookingCalendarTest do
  @moduledoc """
  Choosing the calendar that takes the bookings of meeting types naming no
  calendar (`Calendar.set_default_booking_calendar/3`), and the summary the
  calendar settings show of where bookings go
  (`Calendar.booking_calendars_by_integration/2`).
  """
  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Integrations.Calendar.WriteRefusal
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Security.RateLimiter

  defp google(user, calendar_list, attrs) do
    insert(
      :calendar_integration,
      Keyword.merge([user: user, provider: "google", calendar_list: calendar_list], attrs)
    )
  end

  defp insert_calendar(integration, calendar) do
    integration = Repo.reload!(integration)

    integration
    |> Changeset.change(calendar_list: integration.calendar_list ++ [calendar])
    |> Repo.update!()
  end

  defp entry(integration, calendar_id) do
    integration = Repo.reload!(integration)
    Enum.find(integration.calendar_list, &(CalendarEntry.normalize(&1).id == calendar_id))
  end

  defp budget_left(user_id) do
    fn -> RateLimiter.check(:integration_write, user_id) end
    |> Stream.repeatedly()
    |> Enum.take_while(&(&1 == :ok))
    |> length()
  end

  defp exhaust_write_budget(user_id) do
    fn -> RateLimiter.check(:integration_write, user_id) end
    |> Stream.repeatedly()
    |> Enum.find(&match?({:error, :rate_limited, _message}, &1))
  end

  describe "a connection that refused a booking" do
    setup do
      user = insert(:user)
      calendars = [%{id: "work", primary: true, selected: true}, %{id: "team", selected: true}]
      integration = google(user, calendars, default_booking_calendar_id: "work")
      insert(:profile, user: user, primary_calendar_integration_id: integration.id)
      {:ok, _flagged, :new_flag} = WriteRefusal.flag(integration)

      %{user: user, integration: Repo.reload!(integration)}
    end

    test "takes bookings again in the calendar its owner chooses instead", ctx do
      assert BookingIntegrationResolver.resolve(ctx.user.id) == nil

      assert %{fallback?: false, default_id: nil, choosable_ids: ["team"]} =
               Calendar.booking_calendars_by_integration(ctx.user.id, [ctx.integration])[
                 ctx.integration.id
               ]

      assert {:ok, %{needs_reauth: false}} =
               Calendar.set_default_booking_calendar(ctx.user.id, ctx.integration.id, "team")

      assert %{default_booking_calendar_id: "team", sync_error: nil, writes_refused_at: nil} =
               BookingIntegrationResolver.resolve(ctx.user.id)
    end

    test "offers the choice while another connection takes the bookings meanwhile", ctx do
      other =
        google(
          ctx.user,
          [%{id: "side", primary: true, selected: true}, %{id: "b", selected: true}],
          default_booking_calendar_id: "side"
        )

      assert %{fallback?: true, choosable_ids: ["b"]} =
               Calendar.booking_calendars_by_integration(ctx.user.id, [ctx.integration, other])[
                 other.id
               ]

      assert {:ok, _updated} =
               Calendar.set_default_booking_calendar(ctx.user.id, ctx.integration.id, "team")

      assert %{id: resolved_id} = BookingIntegrationResolver.resolve(ctx.user.id)
      assert resolved_id == ctx.integration.id
    end

    test "stays flagged when the calendar that refused it is chosen again", ctx do
      assert {:ok, _updated} =
               Calendar.set_default_booking_calendar(ctx.user.id, ctx.integration.id, "work")

      assert %{needs_reauth: true, reauth_cause: :write_unauthorized} =
               Repo.reload!(ctx.integration)
    end

    test "stays flagged while a meeting type books into the calendar that refused it", ctx do
      insert(:meeting_type,
        user: ctx.user,
        calendar_integration_id: ctx.integration.id,
        target_calendar_id: "team"
      )

      {:ok, _flagged, _news} =
        ctx.integration |> BookingIntegrationResolver.booking_into("team") |> WriteRefusal.flag()

      insert_calendar(ctx.integration, %{id: "rota", selected: true})

      assert {:ok, _updated} =
               Calendar.set_default_booking_calendar(ctx.user.id, ctx.integration.id, "rota")

      assert %{needs_reauth: true, writes_refused_calendar_id: "team"} =
               Repo.reload!(ctx.integration)
    end

    test "offers no choice while something else is wrong with it too", ctx do
      {:ok, _reflagged} =
        ReauthHandling.flag_and_notify(
          :calendar,
          ctx.integration,
          "The provider rejected the stored credentials.",
          :rejected_credentials
        )

      integration = Repo.reload!(ctx.integration)

      assert %{choosable_ids: []} =
               Calendar.booking_calendars_by_integration(ctx.user.id, [integration])[
                 integration.id
               ]

      assert {:error, :not_bookable} =
               Calendar.set_default_booking_calendar(ctx.user.id, integration.id, "team")
    end
  end

  describe "set_default_booking_calendar/3" do
    setup do
      user = insert(:user)

      integration =
        google(
          user,
          [
            %{id: "work", primary: true, selected: true},
            %{id: "team", selected: true, blocks_availability: false},
            %{id: "unused", selected: false},
            %{id: "holidays", selected: true, read_only: true},
            %{id: "colleague", selected: true, read_only: true, free_busy_only: true}
          ],
          default_booking_calendar_id: "work"
        )

      %{user: user, integration: integration}
    end

    test "stores the calendar as the default and makes it block", ctx do
      assert {:ok, updated} =
               Calendar.set_default_booking_calendar(ctx.user.id, ctx.integration.id, "team")

      assert updated.default_booking_calendar_id == "team"
      assert Repo.reload!(ctx.integration).default_booking_calendar_id == "team"
      assert %{selected: true, blocks_availability: true} = entry(ctx.integration, "team")
      # The calendar it replaces keeps blocking.
      assert %{blocks_availability: true} = entry(ctx.integration, "work")
    end

    test "refuses a calendar that cannot take bookings", ctx do
      for calendar_id <- ["unused", "holidays", "colleague", "not-listed"] do
        assert {:error, :not_bookable} =
                 Calendar.set_default_booking_calendar(
                   ctx.user.id,
                   ctx.integration.id,
                   calendar_id
                 )
      end

      assert Repo.reload!(ctx.integration).default_booking_calendar_id == "work"
    end

    test "refuses a connection that is not the one meeting types naming no calendar book into",
         ctx do
      other = google(ctx.user, [%{id: "side", primary: true, selected: true}], [])
      insert(:profile, user: ctx.user, primary_calendar_integration_id: ctx.integration.id)

      assert {:error, :not_bookable} =
               Calendar.set_default_booking_calendar(ctx.user.id, other.id, "side")

      assert Repo.reload!(other).default_booking_calendar_id == nil

      assert {:ok, _updated} =
               Calendar.set_default_booking_calendar(ctx.user.id, ctx.integration.id, "team")
    end

    test "judges the calendar as it is when written, not as the caller read it", ctx do
      stale = Repo.reload!(ctx.integration)

      # Deselected after the caller read the integration, before the write.
      ctx.integration
      |> Changeset.change(
        calendar_list: [
          %{id: "work", primary: true, selected: true},
          %{id: "team", selected: false, blocks_availability: false}
        ]
      )
      |> Repo.update!()

      assert {:error, :not_bookable} = Blocking.choose_default_booking_calendar(stale, "team")
      assert Repo.reload!(ctx.integration).default_booking_calendar_id == "work"
    end

    test "cannot reach another user's integration", ctx do
      intruder = insert(:user)

      assert {:error, :not_found} =
               Calendar.set_default_booking_calendar(intruder.id, ctx.integration.id, "team")

      assert Repo.reload!(ctx.integration).default_booking_calendar_id == "work"
    end

    test "is refused once the owner's write budget is spent", ctx do
      exhaust_write_budget(ctx.user.id)

      assert {:error, {:rate_limited, message}} =
               Calendar.set_default_booking_calendar(ctx.user.id, ctx.integration.id, "team")

      assert byte_size(message) > 0
      assert Repo.reload!(ctx.integration).default_booking_calendar_id == "work"
    end

    test "draws on the owner's write budget", ctx do
      assert {:ok, _updated} =
               Calendar.set_default_booking_calendar(ctx.user.id, ctx.integration.id, "team")

      assert budget_left(ctx.user.id) == budget_left(insert(:user).id) - 1
    end
  end

  describe "set_default_booking_calendar/3 on an Exchange login" do
    setup do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "exchange",
          calendar_list: [
            %{id: "main", primary: true, selected: true},
            %{id: "projects", selected: true},
            %{
              id: "alex",
              selected: true,
              owner_name: "Alex",
              owner_address: "alex@example.com"
            }
          ],
          default_booking_calendar_id: "main"
        )

      %{user: user, integration: integration}
    end

    test "takes another person's calendar the login can write to", ctx do
      assert {:ok, %{default_booking_calendar_id: "alex"}} =
               Calendar.set_default_booking_calendar(ctx.user.id, ctx.integration.id, "alex")
    end

    test "refuses a folder of the login's own mailbox, which cannot block", ctx do
      assert {:error, :not_bookable} =
               Calendar.set_default_booking_calendar(ctx.user.id, ctx.integration.id, "projects")

      assert Repo.reload!(ctx.integration).default_booking_calendar_id == "main"
    end
  end

  describe "booking_calendars_by_integration/2" do
    setup do
      user = insert(:user)

      primary =
        google(
          user,
          [%{id: "work", primary: true, selected: true}, %{id: "team", selected: true}],
          default_booking_calendar_id: "work"
        )

      other =
        google(user, [%{id: "home", primary: true, selected: true}],
          default_booking_calendar_id: "home"
        )

      insert(:profile, user: user, primary_calendar_integration_id: primary.id)

      %{user: user, primary: primary, other: other}
    end

    defp summary(%{user: user, primary: primary, other: other}) do
      Calendar.booking_calendars_by_integration(user.id, [primary, other])
    end

    test "counts the meeting types naming no calendar against the primary's default", ctx do
      insert_list(2, :meeting_type, user: ctx.user)
      insert(:meeting_type, user: ctx.user, is_archived: true)

      insert(:meeting_type,
        user: ctx.user,
        calendar_integration_id: ctx.primary.id,
        target_calendar_id: "team"
      )

      insert(:meeting_type,
        user: ctx.user,
        calendar_integration_id: ctx.other.id,
        target_calendar_id: "home"
      )

      summary = summary(ctx)

      assert %{fallback?: true, default_id: "work", meeting_types: %{"work" => 2, "team" => 1}} =
               summary[ctx.primary.id]

      assert %{fallback?: false, default_id: nil, meeting_types: %{"home" => 1}} =
               summary[ctx.other.id]

      assert "home" in summary[ctx.other.id].ids
    end

    test "counts a meeting type against the calendar it names, not the default", ctx do
      insert(:meeting_type,
        user: ctx.user,
        calendar_integration_id: ctx.primary.id,
        target_calendar_id: "work"
      )

      assert %{meeting_types: %{"work" => 1}} = summary(ctx)[ctx.primary.id]
    end

    test "follows the default to the calendar chosen for bookings", ctx do
      insert(:meeting_type, user: ctx.user)

      assert {:ok, _updated} =
               Calendar.set_default_booking_calendar(ctx.user.id, ctx.primary.id, "team")

      primary = Repo.reload!(ctx.primary)

      assert %{default_id: "team", meeting_types: meeting_types} =
               summary(%{ctx | primary: primary})[primary.id]

      assert meeting_types == %{"team" => 1}
    end
  end
end
