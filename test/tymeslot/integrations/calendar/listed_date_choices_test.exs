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
    assert Bookability.for_user(user.id) == Map.new(dates, &{{integration.id, &1}, false})

    assert ColourOverrides.overrides_for(user.id) == %{
             external(integration, first) => "sage",
             external(integration, second) => "grape",
             external(integration, third) => "sage"
           }
  end

  test "dates long over take none", ctx do
    %{user: user, integration: integration, start: start} = ctx
    sync(ctx, [])
    :ok = Bookability.set(user.id, integration.id, "shift", true)

    sync(ctx, ["RDATE;TZID=Europe/Berlin:#{nine(Date.add(start, -400))}"])

    assert Bookability.for_user(user.id) == %{{integration.id, "shift_#{nine(start)}"} => true}
  end

  defp external(integration, uid), do: {:external, integration.id, uid}
end
