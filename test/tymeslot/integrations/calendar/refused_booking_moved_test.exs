defmodule Tymeslot.Integrations.Calendar.RefusedBookingMovedTest do
  @moduledoc """
  A connection that refused a booking (`WriteRefusal`) is put back into use
  by a meeting type moved off the calendar that refused it, and by no other
  move. The default booking calendar's own moves are in
  `Tymeslot.Integrations.Calendar.DefaultBookingCalendarTest`.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  import Tymeslot.AvailabilityTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Integrations.Calendar.WriteRefusal
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.MeetingTypes

  setup do
    %{user: user} = create_bookable_profile(timezone: "Etc/UTC")

    integration =
      google_integration(user, [
        %{id: "work", name: "Work", selected: true, primary: true},
        %{id: "team", name: "Team", selected: true},
        %{id: "rota", name: "Rota", selected: true, blocks_availability: false}
      ])

    {:ok, _flagged, :new_flag} = WriteRefusal.flag(integration)

    %{user: user, integration: integration}
  end

  defp google_integration(user, [%{id: default_id} | _rest] = calendars) do
    insert(:calendar_integration,
      user: user,
      provider: "google",
      calendar_list: calendars,
      default_booking_calendar_id: default_id
    )
  end

  defp targeting(integration, calendar_id),
    do: %{calendar_integration_id: integration.id, target_calendar_id: calendar_id}

  defp refused_by(integration, calendar_id) do
    {:ok, _flagged, _news} =
      integration |> BookingIntegrationResolver.booking_into(calendar_id) |> WriteRefusal.flag()
  end

  defp move_from_team_to_rota(ctx) do
    meeting_type =
      insert(:meeting_type, [user: ctx.user] ++ Keyword.new(targeting(ctx.integration, "team")))

    assert {:ok, _updated} =
             MeetingTypes.update_meeting_type(meeting_type, %{target_calendar_id: "rota"})

    Repo.reload!(ctx.integration)
  end

  test "a meeting type puts it back into use when moved off the calendar that refused", ctx do
    refused_by(ctx.integration, "team")

    assert %{needs_reauth: false, writes_refused_at: nil, writes_refused_calendar_id: nil} =
             move_from_team_to_rota(ctx)
  end

  test "a meeting type leaves it flagged when moved between its other calendars", ctx do
    assert %{
             needs_reauth: true,
             writes_refused_at: %DateTime{},
             writes_refused_calendar_id: "work"
           } = move_from_team_to_rota(ctx)
  end

  test "a meeting type leaves it flagged when moved onto the calendar that refused", ctx do
    refused_by(ctx.integration, "rota")

    assert %{needs_reauth: true} = move_from_team_to_rota(ctx)
  end

  test "a meeting type puts it back into use when nothing books into the calendar that refused",
       ctx do
    refused_by(ctx.integration, "archive")

    assert %{needs_reauth: false} = move_from_team_to_rota(ctx)
  end

  # A finished one-off event, which books into nothing.
  test "a meeting type puts it back into use when only an archived one names the calendar that refused",
       ctx do
    insert(
      :meeting_type,
      [user: ctx.user, is_archived: true] ++ Keyword.new(targeting(ctx.integration, "rota"))
    )

    refused_by(ctx.integration, "rota")

    meeting_type =
      insert(:meeting_type, [user: ctx.user] ++ Keyword.new(targeting(ctx.integration, "team")))

    assert {:ok, _updated} =
             MeetingTypes.update_meeting_type(meeting_type, %{target_calendar_id: "work"})

    refute Repo.reload!(ctx.integration).needs_reauth
  end

  test "a meeting type puts it back into use with any move when the calendar that refused is unknown",
       ctx do
    ctx.integration
    |> Repo.reload!()
    |> Changeset.change(writes_refused_calendar_id: nil)
    |> Repo.update!()

    assert %{needs_reauth: false} = move_from_team_to_rota(ctx)
  end

  test "a meeting type puts it back into use when moved off its default calendar", ctx do
    meeting_type = insert(:meeting_type, user: ctx.user)

    assert {:ok, updated} =
             MeetingTypes.update_meeting_type(meeting_type, targeting(ctx.integration, "work"))

    assert Repo.reload!(ctx.integration).needs_reauth

    assert {:ok, _updated} =
             MeetingTypes.update_meeting_type(updated, %{target_calendar_id: "team"})

    refute Repo.reload!(ctx.integration).needs_reauth
  end

  test "a meeting type leaves it flagged when new, or moved there from another connection", ctx do
    assert {:ok, _created} =
             MeetingTypes.create_meeting_type(
               Map.merge(targeting(ctx.integration, "team"), %{
                 user_id: ctx.user.id,
                 name: "Team call",
                 duration_minutes: 30
               })
             )

    other = google_integration(ctx.user, [%{id: "side", selected: true}])
    elsewhere = insert(:meeting_type, [user: ctx.user] ++ Keyword.new(targeting(other, "side")))

    assert {:ok, _updated} =
             MeetingTypes.update_meeting_type(elsewhere, targeting(ctx.integration, "team"))

    assert Repo.reload!(ctx.integration).needs_reauth
  end

  test "a meeting type leaves a flag raised for something else since", ctx do
    {:ok, _reflagged} =
      ReauthHandling.flag_and_notify(
        :calendar,
        ctx.integration,
        "The provider rejected the stored credentials.",
        :rejected_credentials
      )

    meeting_type = insert(:meeting_type, user: ctx.user)

    assert {:ok, _updated} =
             MeetingTypes.update_meeting_type(meeting_type, targeting(ctx.integration, "team"))

    assert %{
             needs_reauth: true,
             reauth_cause: :rejected_credentials,
             sync_error: "The provider rejected the stored credentials.",
             writes_refused_at: nil
           } = Repo.reload!(ctx.integration)
  end
end
