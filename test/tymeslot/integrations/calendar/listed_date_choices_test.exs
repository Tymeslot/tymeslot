defmodule Tymeslot.Integrations.Calendar.ListedDateChoicesTest do
  @moduledoc """
  What becomes of the organiser's choices on a CalDAV event cached under its
  own UID once a sync caches it as the dates it lists.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar

  alias Tymeslot.Availability.Bookability
  alias Tymeslot.Integrations.Calendar.ColourOverrides
  alias Tymeslot.Integrations.Calendar.ICalNormaliser
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Sync

  setup do
    user = insert(:user)
    integration = insert(:calendar_integration, user: user, provider: "caldav")
    %{user: user, integration: integration, start: Date.add(Date.utc_today(), 10)}
  end

  # A shift at nine in the morning in Berlin, stored by a sync.
  defp sync(%{integration: integration, start: start}, lines) do
    document =
      Enum.join(
        [
          "BEGIN:VCALENDAR",
          "VERSION:2.0",
          "BEGIN:VEVENT",
          "UID:shift",
          "DTSTART;TZID=Europe/Berlin:#{nine(start)}",
          "DURATION:PT1H",
          "SUMMARY:Shift"
        ] ++ lines ++ ["END:VEVENT", "END:VCALENDAR"],
        "\r\n"
      )

    {:ok, raw} = ICalParser.parse(document)

    context = %{
      calendar_integration_id: integration.id,
      provider_calendar_id: "/cal/",
      synced_at: DateTime.utc_now(),
      expansion_range: Sync.booking_window()
    }

    {:ok, events} =
      raw
      |> Enum.map(&Map.put(&1, :href, "/cal/shift.ics"))
      |> ICalNormaliser.normalise_events(context, :caldav)

    {:ok, _count} = Sync.upsert_cache(integration, events)
    :ok
  end

  defp nine(date), do: Date.to_iso8601(date, :basic) <> "T090000"

  defp cached_uids(integration) do
    Repo.all(
      from(e in ProviderCalendarEventSchema,
        where: e.calendar_integration_id == ^integration.id,
        order_by: e.uid,
        select: e.uid
      )
    )
  end

  test "every date takes them over, bar one that has its own", ctx do
    %{user: user, integration: integration, start: start} = ctx
    sync(ctx, [])
    assert cached_uids(integration) == ["shift"]

    [first, second, third] =
      dates = for days <- [0, 1, 2], do: "shift_#{nine(Date.add(start, days))}"

    {:ok, _colour} =
      ColourOverrides.set_event_colour(user.id, external(integration, "shift"), "sage")

    {:ok, _colour} =
      ColourOverrides.set_event_colour(user.id, external(integration, second), "grape")

    :ok = Bookability.set(user.id, integration.id, "shift", false)

    sync(ctx, ["RDATE;TZID=Europe/Berlin:#{nine(Date.add(start, 1))},#{nine(Date.add(start, 2))}"])

    assert cached_uids(integration) == dates
    # Whether it takes bookings stays one choice for all of them.
    assert Bookability.for_user(user.id) == %{{integration.id, "shift"} => false}

    assert ColourOverrides.overrides_for(user.id) == %{
             external(integration, first) => "sage",
             external(integration, second) => "grape",
             external(integration, third) => "sage"
           }
  end

  test "dates long over take none", ctx do
    %{user: user, integration: integration, start: start} = ctx
    sync(ctx, [])

    {:ok, _colour} =
      ColourOverrides.set_event_colour(user.id, external(integration, "shift"), "sage")

    sync(ctx, ["RDATE;TZID=Europe/Berlin:#{nine(Date.add(start, -400))}"])

    assert ColourOverrides.overrides_for(user.id) == %{
             external(integration, "shift_#{nine(start)}") => "sage"
           }
  end

  test "whether it takes bookings goes back to the calendar's say once it repeats by a rule",
       ctx do
    sync(ctx, [])
    :ok = Bookability.set(ctx.user.id, ctx.integration.id, "shift", false)

    sync(ctx, ["RRULE:FREQ=DAILY;COUNT=3"])

    assert length(cached_uids(ctx.integration)) == 3
    assert Bookability.for_user(ctx.user.id) == %{}
  end

  test "a choice for a whole series holds for dates cached later, and goes with the last", ctx do
    %{user: user, integration: integration, start: start} = ctx
    sync(ctx, ["RRULE:FREQ=DAILY;COUNT=2"])
    :ok = Bookability.set_series(user.id, integration.id, "shift", false)
    chosen = %{{integration.id, "shift"} => false}

    sync(ctx, ["RRULE:FREQ=DAILY;COUNT=3"])
    [first | later] = cached_uids(integration)
    assert "shift_#{nine(Date.add(start, 2))}" in later

    ProviderCalendarEventQueries.delete_by_uids(integration.id, later)
    assert Bookability.for_user(user.id) == chosen

    ProviderCalendarEventQueries.delete_by_uids(integration.id, [first])
    assert Bookability.for_user(user.id) == %{}
  end

  defp external(integration, uid), do: {:external, integration.id, uid}
end
