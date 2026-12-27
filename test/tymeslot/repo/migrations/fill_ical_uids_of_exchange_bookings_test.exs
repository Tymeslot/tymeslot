defmodule Tymeslot.Repo.Migrations.FillIcalUidsOfExchangeBookingsTest do
  @moduledoc """
  A UID given to a booking names the event that is looked for once its id is
  gone. A wrong one, or none, decides whether a second event is written, so what
  matters is which bookings are given one.
  """
  use Tymeslot.DataCase, async: false

  @moduletag :meetings
  @moduletag :calendar
  @moduletag :migrations
  @moduletag sync: :migrations

  import Tymeslot.Factory

  alias Tymeslot.Test.MigrationRunner

  @version 20_261_225_085_132

  setup do
    user = insert(:user)
    %{user: user, exchange: insert(:calendar_integration, user: user, provider: "exchange")}
  end

  test "an upcoming booking is given the UID its event is cached under", ctx do
    meeting = booking(ctx.exchange, "item-1")
    cache(ctx.exchange, "item-1", uid: "uid-1")

    assert filled(meeting) == "uid-1"
  end

  test "a booking whose event is not cached is left without one", ctx do
    meeting = booking(ctx.exchange, "item-1")
    cache(ctx.exchange, "item-2", uid: "uid-2")

    assert filled(meeting) == nil
  end

  test "a row cached under the event's own id gives none", ctx do
    meeting = booking(ctx.exchange, "item-1")
    cache(ctx.exchange, "item-1", uid: "item-1")

    assert filled(meeting) == nil
  end

  test "an occurrence's row gives none", ctx do
    meeting = booking(ctx.exchange, "item-1")
    cache(ctx.exchange, "item-1", uid: "uid-1", recurring_event_id: "master")

    assert filled(meeting) == nil
  end

  test "only the calendar the booking is in is asked", ctx do
    meeting = booking(ctx.exchange, "item-1")
    other = insert(:calendar_integration, user: ctx.user, provider: "exchange")
    cache(other, "item-1", uid: "uid-1")

    assert filled(meeting) == nil
  end

  test "a UID the booking has is kept", ctx do
    meeting = booking(ctx.exchange, "item-1", provider_event_ical_uid: "written")
    cache(ctx.exchange, "item-1", uid: "uid-1")

    assert filled(meeting) == "written"
  end

  test "a booking that is over, or on another provider, is left alone", ctx do
    ended = DateTime.add(DateTime.utc_now(:second), -2, :day)

    over =
      booking(ctx.exchange, "item-1",
        start_time: DateTime.add(ended, -30, :minute),
        end_time: ended
      )

    cache(ctx.exchange, "item-1", uid: "uid-1")

    google = insert(:calendar_integration, user: ctx.user, provider: "google")
    on_google = booking(google, "event-1")
    cache(google, "event-1", uid: "event-1@google.com")

    assert filled(over) == nil
    assert filled(on_google) == nil
  end

  defp booking(integration, event_id, attrs \\ []) do
    start_time = DateTime.add(DateTime.utc_now(:second), 2, :day)

    base = [
      organizer_user_id: integration.user_id,
      calendar_integration_id: integration.id,
      provider_event_id: event_id,
      start_time: start_time,
      end_time: DateTime.add(start_time, 30, :minute)
    ]

    insert(:meeting, Keyword.merge(base, attrs))
  end

  defp cache(integration, event_id, attrs) do
    base = [
      calendar_integration: integration,
      provider: integration.provider,
      provider_event_id: event_id
    ]

    insert(:provider_calendar_event, base ++ attrs)
  end

  defp filled(meeting) do
    MigrationRunner.replay!(@version)
    Repo.reload!(meeting).provider_event_ical_uid
  end
end
