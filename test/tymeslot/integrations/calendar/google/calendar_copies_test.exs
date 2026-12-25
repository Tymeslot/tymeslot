defmodule Tymeslot.Integrations.Calendar.Google.CalendarCopiesTest do
  @moduledoc """
  One meeting held by several calendars of a Google integration: whose copy
  the cached row is, and what becomes of it when one calendar loses its copy.
  The API client is mocked at its behaviour; everything from the sync cycle
  down to the cache and the bookings is real.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.Factory
  import Tymeslot.Test.ClockHelpers

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.AvailabilityView
  alias Tymeslot.Integrations.Calendar.BookabilityOverrideQueries
  alias Tymeslot.Integrations.Calendar.BookabilityOverrideSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Google.SyncCycle
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Workers.CheckGoogleBookingWorker
  alias Tymeslot.Workers.SyncGoogleCalendarWorker

  setup :verify_on_exit!

  @booking "host@example.com"
  @own "side-project@group.calendar.google.com"
  @shared "colleague@example.com"
  @uid "planning@google.com"

  setup do
    integration = integration([calendar(@booking, primary: true), shared_calendar()])
    %{integration: integration}
  end

  defp integration(calendar_list, attrs \\ []) do
    inserted =
      insert(
        :calendar_integration,
        Keyword.merge(
          [
            provider: "google",
            google_sync_token: "valid-token",
            default_booking_calendar_id: @booking,
            calendar_list: calendar_list
          ],
          attrs
        )
      )

    reload(inserted)
  end

  defp reload(integration) do
    {:ok, loaded} = CalendarIntegrationQueries.get(integration.id)
    loaded
  end

  defp calendar(id, attrs \\ []) do
    Enum.into(attrs, %{"id" => id, "name" => id, "selected" => true}, fn {key, value} ->
      {to_string(key), value}
    end)
  end

  defp shared_calendar(attrs \\ []),
    do: calendar(@shared, Keyword.merge([owner_address: @shared], attrs))

  defp start_at do
    DateTime.utc_now()
    |> DateTime.add(3, :day)
    |> Map.merge(%{hour: 9, minute: 0, second: 0, microsecond: {0, 6}})
  end

  defp copy(summary, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => "planning",
        "iCalUID" => @uid,
        "status" => "confirmed",
        "summary" => summary,
        "start" => %{"dateTime" => DateTime.to_iso8601(start_at())},
        "end" => %{"dateTime" => start_at() |> DateTime.add(1, :hour) |> DateTime.to_iso8601()}
      },
      attrs
    )
  end

  defp cancelled, do: %{"id" => "planning", "iCalUID" => @uid, "status" => "cancelled"}

  # The row as an earlier run left it, filed under `calendar_id`.
  defp cached(integration, calendar_id, attrs \\ []) do
    earlier = DateTime.add(DateTime.utc_now(:microsecond), -3600, :second)

    insert(
      :provider_calendar_event,
      Keyword.merge(
        [
          calendar_integration: integration,
          provider_calendar_id: calendar_id,
          uid: @uid,
          provider_event_id: "planning",
          summary: "Cached",
          start_at: start_at(),
          end_at: DateTime.add(start_at(), 1, :hour),
          synced_at: earlier,
          inserted_at: earlier,
          updated_at: earlier
        ],
        attrs
      )
    )
  end

  # Runs one sync in which the booking calendar's delta reports `delta` and
  # each calendar named in `listings` is listed once. A calendar listed
  # without being named fails the test.
  defp sync(integration, delta, listings, opts \\ []) do
    expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
      {:ok, %{events: delta, next_sync_token: "next-token"}}
    end)

    expect(GoogleCalendarAPIMock, :list_events, map_size(listings), fn _integration, id, _s, _e ->
      case Map.fetch!(listings, id) do
        events when is_list(events) -> {:ok, events}
        error -> error
      end
    end)

    SyncCycle.run(integration, opts)
  end

  defp row(integration) do
    case Repo.get_by(ProviderCalendarEventSchema,
           calendar_integration_id: integration.id,
           uid: @uid
         ) do
      nil -> nil
      event -> {event.provider_calendar_id, event.summary}
    end
  end

  describe "a meeting both the booking calendar and a shared calendar hold" do
    test "is the booking calendar's copy, whichever was cached first",
         %{integration: integration} do
      cached(integration, @shared)

      assert :ok = sync(integration, [copy("Host's")], %{@shared => [copy("Colleague's")]})
      assert row(integration) == {@booking, "Host's"}
    end

    test "keeps its row and calendar when the colleague removes their copy",
         %{integration: integration} do
      cached(integration, @booking)

      assert :ok = sync(integration, [], %{@shared => []})
      assert row(integration) == {@booking, "Cached"}
    end

    test "is kept when the row was filed under the shared calendar, which no longer holds it",
         %{integration: integration} do
      cached(integration, @shared)

      assert :ok = sync(integration, [], %{@shared => [], @booking => [copy("Host's")]})
      assert row(integration) == {@booking, "Host's"}
    end

    test "is handed to the shared calendar when the host's copy is cancelled, with the owner's choice",
         %{integration: integration} do
      %{id: id} = cached(integration, @booking)

      {:ok, _override} =
        BookabilityOverrideQueries.upsert(integration.user_id, integration.id, @uid, false)

      assert :ok = sync(integration, [cancelled()], %{@shared => [copy("Colleague's")]})

      assert row(integration) == {@shared, "Colleague's"}
      assert Repo.get(ProviderCalendarEventSchema, id)
      assert [%{busy: false}] = Repo.all(BookabilityOverrideSchema)
    end

    test "stays the shared calendar's when a cancellation names its uid and the listing is refused",
         %{integration: integration} do
      cached(integration, @shared)

      assert :ok =
               sync(integration, [cancelled()], %{
                 @shared => {:error, :unauthorized, "Forbidden"}
               })

      assert row(integration) == {@shared, "Cached"}
    end
  end

  describe "a meeting no calendar holds any more" do
    test "goes when the booking calendar cancels it", %{integration: integration} do
      cached(integration, @booking)

      assert :ok = sync(integration, [cancelled()], %{@shared => []})
      assert row(integration) == nil
    end

    test "goes, and the cancellation is not read again, though another calendar's listing fails",
         %{integration: integration} do
      cached(integration, @booking)

      assert {:error, _reason} =
               sync(integration, [cancelled()], %{
                 @shared => {:error, :network_error, "Google returned 500"}
               })

      assert row(integration) == nil
      assert reload(integration).google_sync_token == "next-token"
    end

    test "goes when the shared calendar lost it and the booking calendar never held it",
         %{integration: integration} do
      cached(integration, @shared)

      assert :ok = sync(integration, [], %{@shared => [], @booking => []})
      assert row(integration) == nil
    end

    test "stays until the booking calendar can be asked about it", %{integration: integration} do
      cached(integration, @shared)

      assert :ok =
               sync(integration, [], %{
                 @shared => [],
                 @booking => {:error, :network_error, "Google returned 500"}
               })

      assert row(integration) == {@shared, "Cached"}
    end
  end

  describe "a meeting two other calendars hold" do
    test "is the account's own calendar's, and passes to the shared one when that loses it" do
      integration =
        integration([calendar(@booking), shared_calendar(), calendar(@own)])

      assert :ok = sync(integration, [], %{@own => [copy("Own")], @shared => [copy("Shared")]})
      assert row(integration) == {@own, "Own"}

      Repo.update_all(ProviderCalendarEventSchema,
        set: [updated_at: DateTime.add(DateTime.utc_now(:microsecond), -3600, :second)]
      )

      assert :ok = sync(integration, [], %{@own => [], @shared => [copy("Shared")]})
      assert row(integration) == {@shared, "Shared"}
    end

    test "is the one that blocks availability's before one that does not" do
      integration =
        integration([
          calendar(@booking),
          calendar(@own, blocks_availability: false),
          shared_calendar()
        ])

      cached(integration, @own)

      assert :ok = sync(integration, [], %{@own => [copy("Own")], @shared => [copy("Shared")]})
      assert row(integration) == {@shared, "Shared"}
    end
  end

  test "a row filed under a calendar no longer selected passes to a selected one holding a copy" do
    integration =
      integration([calendar(@booking), calendar(@own, selected: false), shared_calendar()])

    cached(integration, @own)

    assert :ok = sync(integration, [], %{@shared => [copy("Shared")]})
    assert row(integration) == {@shared, "Shared"}
  end

  test "a booking calendar that is not shown never hides a meeting a shown calendar holds" do
    integration =
      integration([calendar(@booking, primary: true, selected: false), shared_calendar()],
        default_booking_calendar_id: nil
      )

    cached(integration, @shared)

    assert :ok = sync(integration, [copy("Host's")], %{@shared => [copy("Colleague's")]})
    assert row(integration) == {@shared, "Colleague's"}
  end

  test "the account's default calendar is one calendar, by its alias and by its address" do
    integration =
      integration([calendar(@booking, primary: true), shared_calendar()],
        default_booking_calendar_id: nil
      )

    cached(integration, "primary")

    assert :ok =
             sync(integration, [], %{
               @booking => [copy("Host's")],
               @shared => [copy("Colleague's")]
             })

    assert row(integration) == {@booking, "Host's"}
  end

  test "a meeting gone from the default calendar goes from the cache, under its alias or address" do
    integration =
      integration([calendar(@booking, primary: true, selected: false)],
        default_booking_calendar_id: nil,
        google_sync_token: nil
      )

    cached(integration, "primary")
    cached(integration, @booking, uid: "retro@google.com", provider_event_id: "retro")

    expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
      {:error, :no_sync_token}
    end)

    expect(GoogleCalendarAPIMock, :bootstrap_sync, fn _integration ->
      {:ok, %{events: [], next_sync_token: "next-token"}}
    end)

    assert :ok = SyncCycle.run(integration)
    assert Repo.all(ProviderCalendarEventSchema) == []
  end

  describe "a meeting filed under a calendar Google refuses to list" do
    @refused {:error, :unauthorized, "Insufficient permissions"}

    test "is followed in the next calendar holding it" do
      integration = integration([calendar(@booking), calendar(@own), shared_calendar()])
      cached(integration, @own)

      assert :ok = sync(integration, [], %{@own => @refused, @shared => [copy("Moved")]})
      assert row(integration) == {@shared, "Moved"}
    end

    test "returns to its calendar once that can be read again" do
      integration = integration([calendar(@booking), calendar(@own), shared_calendar()])
      cached(integration, @shared)

      assert :ok = sync(integration, [], %{@own => [copy("Own")], @shared => [copy("Shared")]})
      assert row(integration) == {@own, "Own"}
    end

    test "is kept when no other calendar holds it" do
      integration = integration([calendar(@booking), calendar(@own), shared_calendar()])
      cached(integration, @own)

      assert :ok = sync(integration, [], %{@own => @refused, @shared => []})
      assert row(integration) == {@own, "Cached"}
    end

    test "goes on blocking its time rather than pass to a calendar that does not block" do
      integration =
        integration([
          calendar(@booking),
          calendar(@own),
          shared_calendar(blocks_availability: false)
        ])

      cached(integration, @own)

      assert :ok = sync(integration, [], %{@own => @refused, @shared => [copy("Moved")]})
      assert row(integration) == {@own, "Cached"}
    end
  end

  describe "a meeting filed under a calendar that is gone from Google" do
    @gone {:error, :not_found, "Calendar not found"}

    test "passes to the booking calendar, which holds it, and goes on blocking",
         %{integration: integration} do
      cached(integration, @shared)

      assert :ok = sync(integration, [], %{@shared => @gone, @booking => [copy("Host's")]})

      assert row(integration) == {@booking, "Host's"}
      assert blocking_ids(integration) == [@booking]
    end

    test "keeps its calendar, still blocking, until the booking calendar can be read",
         %{integration: integration} do
      cached(integration, @shared)

      assert :ok =
               sync(integration, [], %{
                 @shared => @gone,
                 @booking => {:error, :network_error, "Google returned 500"}
               })

      assert row(integration) == {@shared, "Cached"}
      assert @shared in blocking_ids(integration)

      assert :ok =
               sync(reload(integration), [], %{@shared => @gone, @booking => [copy("Host's")]})

      assert row(integration) == {@booking, "Host's"}
      assert blocking_ids(integration) == [@booking]
    end

    test "keeps its calendar, still blocking, when another calendar's listing fails" do
      integration = integration([calendar(@booking), calendar(@own), shared_calendar()])
      cached(integration, @own)

      assert {:error, _reason} =
               sync(integration, [], %{
                 @own => @gone,
                 @shared => {:error, :network_error, "Google returned 500"}
               })

      assert row(integration) == {@own, "Cached"}
      assert @own in blocking_ids(integration)
    end
  end

  describe "a meeting filed under a calendar the owner stops using" do
    for state <- [:off, :show] do
      test "passes to the booking calendar, which holds it, when set to #{state}",
           %{integration: integration} do
        cached(integration, @shared)

        assert {:ok, _updated} =
                 Calendar.set_calendar_state(
                   integration.user_id,
                   integration.id,
                   @shared,
                   unquote(state)
                 )

        assert [%{args: args}] = all_enqueued(worker: SyncGoogleCalendarWorker)

        expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
          {:ok, %{events: [], next_sync_token: "next-token"}}
        end)

        stub(GoogleCalendarAPIMock, :list_events, fn
          _integration, @booking, _s, _e -> {:ok, [copy("Host's")]}
          _integration, @shared, _s, _e -> {:ok, [copy("Colleague's")]}
        end)

        assert :ok = perform_job(SyncGoogleCalendarWorker, args)

        assert row(integration) == {@booking, "Host's"}
        assert blocking_ids(integration) == [@booking]
      end
    end

    test "asks for no sync when the calendar has no rows, or goes on blocking",
         %{integration: integration} do
      cached(integration, @booking)

      for state <- [:off, :block, :show] do
        assert {:ok, _updated} =
                 Calendar.set_calendar_state(
                   integration.user_id,
                   integration.id,
                   @shared,
                   state
                 )
      end

      refute_enqueued(worker: SyncGoogleCalendarWorker)

      cached(integration, @shared, uid: "retro@google.com", provider_event_id: "retro")

      assert {:ok, _updated} =
               Calendar.set_calendar_state(integration.user_id, integration.id, @shared, :block)

      refute_enqueued(worker: SyncGoogleCalendarWorker)
    end
  end

  # The calendars whose cached rows take bookable time.
  defp blocking_ids(integration) do
    reloaded = reload(integration)
    %{calendar_list: list} = AvailabilityView.of(reloaded)
    Enum.map(list, & &1.id)
  end

  describe "a booking whose event the booking calendar cancels" do
    defp booking(integration, calendar_path) do
      insert(:meeting,
        organizer_user_id: integration.user_id,
        calendar_integration_id: integration.id,
        calendar_path: calendar_path,
        provider_event_id: "planning",
        seen_calendar_event_id: "planning",
        calendar_uid: @uid,
        status: :confirmed,
        start_time: DateTime.truncate(start_at(), :second),
        end_time: start_at() |> DateTime.add(1, :hour) |> DateTime.truncate(:second)
      )
    end

    defp status(meeting), do: Repo.get(MeetingSchema, meeting.id).status

    defp check do
      assert [job] = all_enqueued(worker: CheckGoogleBookingWorker)
      perform_job(CheckGoogleBookingWorker, job.args)
    end

    # The account's calendars, and an event none of them has unless a test
    # expects otherwise.
    setup do
      stub(GoogleCalendarAPIMock, :list_calendars, fn integration ->
        {:ok, Enum.map(integration.calendar_list, &%{"id" => &1.id, "accessRole" => "owner"})}
      end)

      stub(GoogleCalendarAPIMock, :get_event, fn _integration, _calendar, _id ->
        {:error, :not_found, "No such event"}
      end)

      :ok
    end

    test "is cancelled when it was booked there, though a shared calendar still holds a copy",
         %{integration: integration} do
      meeting = booking(integration, @booking)
      cached(integration, @booking)
      colleagues = copy("Colleague's", %{"organizer" => %{"email" => @booking}})

      expect(GoogleCalendarAPIMock, :get_event, fn _integration, @shared, "planning" ->
        {:ok, colleagues}
      end)

      assert :ok = sync(integration, [cancelled()], %{@shared => [colleagues]})
      assert status(meeting) == :cancelled
    end

    test "is looked up later once the lookups have taken their time" do
      freeze_clock(DateTime.utc_now())
      integration = integration([calendar(@booking), calendar(@own)])
      bookings = [booking(integration, @booking), other_booking(integration)]

      # The first lookup takes three minutes.
      stub(GoogleCalendarAPIMock, :get_event, fn
        _integration, @own, _id ->
          advance_clock(180)
          {:error, :not_found, "No such event"}

        _integration, @booking, _id ->
          {:error, :not_found, "No such event"}
      end)

      delta = [cancelled(), %{cancelled() | "id" => "review", "iCalUID" => "review@google.com"}]
      assert :ok = sync(integration, delta, %{@own => []})
      assert Enum.sort(Enum.map(bookings, &status/1)) == [:cancelled, :confirmed]
      assert reload(integration).google_sync_token == "next-token"

      assert :ok = check()
      assert Enum.map(bookings, &status/1) == [:cancelled, :cancelled]
    end

    defp other_booking(integration) do
      insert(:meeting,
        organizer_user_id: integration.user_id,
        calendar_integration_id: integration.id,
        calendar_path: @booking,
        provider_event_id: "review",
        calendar_uid: "review@google.com",
        status: :confirmed,
        start_time: start_at() |> DateTime.add(1, :day) |> DateTime.truncate(:second),
        end_time: start_at() |> DateTime.add(25, :hour) |> DateTime.truncate(:second)
      )
    end

    test "stands when it was booked into another calendar that still holds its event" do
      integration = integration([calendar(@booking), calendar(@own)])
      meeting = booking(integration, @own)
      cached(integration, @booking)

      expect(GoogleCalendarAPIMock, :get_event, fn _integration, @own, "planning" ->
        {:ok, copy("Booked")}
      end)

      assert :ok = sync(integration, [cancelled()], %{@own => [copy("Booked")]})

      assert status(meeting) == :confirmed
      assert row(integration) == {@own, "Booked"}
    end

    test "is cancelled when the other calendar it was booked into has lost it too" do
      integration = integration([calendar(@booking), calendar(@own)])
      meeting = booking(integration, @own)

      expect(GoogleCalendarAPIMock, :get_event, fn _integration, @own, "planning" ->
        {:ok, cancelled()}
      end)

      assert :ok = sync(integration, [cancelled()], %{@own => []})
      assert status(meeting) == :cancelled
    end

    for gone <- [:not_found, :gone] do
      test "is cancelled when the other calendar answers #{gone} for its event" do
        integration = integration([calendar(@booking), calendar(@own)])
        meeting = booking(integration, @own)

        expect(GoogleCalendarAPIMock, :get_event, fn _integration, @own, "planning" ->
          {:error, unquote(gone), "No such event"}
        end)

        assert :ok = sync(integration, [cancelled()], %{@own => []})
        assert status(meeting) == :cancelled
      end
    end

    test "stands when Google refuses to show the other calendar it was booked into" do
      integration = integration([calendar(@booking), calendar(@own)])
      meeting = booking(integration, @own)

      stub(GoogleCalendarAPIMock, :get_event, fn _integration, @own, "planning" ->
        {:error, :refused, "Forbidden"}
      end)

      assert :ok = sync(integration, [cancelled()], %{@own => []})
      assert status(meeting) == :confirmed
    end

    test "is cancelled later when the other calendar could not be read at first" do
      integration = integration([calendar(@booking), calendar(@own)])
      meeting = booking(integration, @own)

      stub(GoogleCalendarAPIMock, :get_event, fn _integration, @own, "planning" ->
        {:error, :server_error, "HTTP 503"}
      end)

      assert :ok = sync(integration, [cancelled()], %{@own => []})
      assert status(meeting) == :confirmed
      assert reload(integration).google_sync_token == "next-token"

      stub(GoogleCalendarAPIMock, :get_event, fn _integration, _calendar, "planning" ->
        {:error, :not_found, "No such event"}
      end)

      assert :ok = check()
      assert status(meeting) == :cancelled
    end

    test "stands when it names no calendar and the default one still holds its event" do
      integration =
        integration([calendar("me@example.com", primary: true), calendar(@booking)])

      meeting = booking(integration, nil)

      expect(GoogleCalendarAPIMock, :get_event, fn _integration, "primary", "planning" ->
        {:ok, copy("Booked")}
      end)

      assert :ok = sync(integration, [cancelled()], %{"me@example.com" => [copy("Booked")]})
      assert status(meeting) == :confirmed
    end

    test "is not looked up once it is over" do
      integration = integration([calendar(@booking), calendar(@own)])
      meeting = booking(integration, @own)

      meeting
      |> Changeset.change(
        start_time: DateTime.add(DateTime.utc_now(:second), -2, :hour),
        end_time: DateTime.add(DateTime.utc_now(:second), -1, :hour)
      )
      |> Repo.update!()

      # A lookup would fail the test: none is expected.
      assert :ok = sync(integration, [cancelled()], %{@own => []})
      assert status(meeting) == :confirmed
    end
  end
end
