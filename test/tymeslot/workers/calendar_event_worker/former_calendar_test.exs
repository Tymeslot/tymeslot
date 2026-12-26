defmodule Tymeslot.Workers.CalendarEventWorker.FormerCalendarTest do
  @moduledoc """
  A booking stays in the calendar it was made in when its host moves later
  bookings to another. If that old calendar then refuses a change to the
  booking, only that one event is left as it was: the connection goes on
  taking bookings into the calendars it uses now.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integrations

  import Mox

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  @refused "A calendar new bookings no longer go to refused the write"

  setup :verify_on_exit!

  setup do
    user = insert(:user)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "google",
        default_booking_calendar_id: "work",
        calendar_list: [
          %{id: "work", name: "Work", selected: true, primary: true},
          %{id: "team", name: "Team", selected: true}
        ]
      )

    %{user: user, integration: integration}
  end

  defp booked_into(ctx, calendar_path, attrs \\ []) do
    insert(
      :meeting,
      Keyword.merge(
        [
          organizer_user_id: ctx.user.id,
          calendar_integration_id: ctx.integration.id,
          calendar_path: calendar_path,
          calendar_uid: "booked-event"
        ],
        attrs
      )
    )
  end

  defp refuse_update,
    do:
      expect(Tymeslot.CalendarMock, :update_event, fn _uid, _data, _ctx ->
        {:error, :unauthorized}
      end)

  defp refuse_create(ctx) do
    expect(Tymeslot.CalendarMock, :create_event, fn _data, _ctx ->
      {:error, {:unauthorized, %{integration_id: ctx.integration.id, calendar_id: "team"}}}
    end)
  end

  defp assert_told(meeting) do
    assert [%{args: %{"change" => "update", "error_reason" => "former_calendar_refused"} = args}] =
             all_enqueued(worker: EmailWorker)

    assert args["meeting_id"] == meeting.id
  end

  defp write(action, meeting),
    do: perform_job(CalendarEventWorker, %{"action" => action, "meeting_id" => meeting.id})

  defp flagged?(ctx), do: Repo.reload!(ctx.integration).needs_reauth

  defp takes_bookings?(ctx) do
    match?(
      %{id: id} when id == ctx.integration.id,
      BookingIntegrationResolver.resolve(ctx.user.id)
    )
  end

  test "a refused reschedule leaves the connection taking bookings", ctx do
    refuse_update()

    assert {:discard, @refused} = write("update", booked_into(ctx, "team"))

    assert CalendarEventWorker.expected_outcome?(@refused)
    refute flagged?(ctx)
    assert takes_bookings?(ctx)

    # Nothing is flagged, so no other email tells the host of it.
    assert [%{args: %{"change" => "update", "error_reason" => "former_calendar_refused"}}] =
             all_enqueued(worker: EmailWorker)
  end

  test "so does a refused cancellation", ctx do
    expect(Tymeslot.CalendarMock, :delete_event, fn _uid, _ctx, _opts ->
      {:error, :unauthorized}
    end)

    assert {:discard, @refused} = write("delete", booked_into(ctx, "team", status: :cancelled))

    refute flagged?(ctx)
    assert takes_bookings?(ctx)
  end

  # Deleted by hand, so the update writes it anew where it was.
  test "so does a refused event an update had to write again", ctx do
    expect(Tymeslot.CalendarMock, :update_event, fn _uid, _data, _ctx ->
      {:error, :not_found}
    end)

    refuse_create(ctx)

    meeting = booked_into(ctx, "team")
    assert {:discard, @refused} = write("update", meeting)

    refute flagged?(ctx)
    assert_told(meeting)
  end

  # A booking moved off Teams, whose event no update can take the room off.
  test "so does a refused replacement of its event", ctx do
    ctx.integration |> Changeset.change(provider: "outlook") |> Repo.update!()
    refuse_create(ctx)

    meeting = booked_into(ctx, "team", provider_event_id: "teams-event")

    assert {:discard, @refused} =
             perform_job(CalendarEventWorker, %{
               "action" => "replace",
               "meeting_id" => meeting.id,
               "event_id" => "teams-event"
             })

    refute flagged?(ctx)
    assert_told(meeting)
  end

  test "an archived meeting type does not make it one bookings go to", ctx do
    insert(:meeting_type,
      user: ctx.user,
      calendar_integration: ctx.integration,
      target_calendar_id: "team",
      is_archived: true
    )

    refuse_update()

    assert {:discard, @refused} = write("update", booked_into(ctx, "team"))
    refute flagged?(ctx)
  end

  # Booked just before the host chose another calendar. No other email covers
  # it, since nothing is flagged.
  test "a refused new event is reported to the host by itself", ctx do
    meeting = booked_into(ctx, "team", calendar_uid: UUID.generate())

    refuse_create(ctx)
    assert {:discard, @refused} = write("create", meeting)

    refute flagged?(ctx)

    assert [%{args: %{"action" => "send_calendar_sync_error", "meeting_id" => id} = args}] =
             all_enqueued(worker: EmailWorker)

    assert id == meeting.id
    assert args["error_reason"] == "former_calendar_refused"
  end

  describe "the connection is flagged when bookings still go to the calendar that refused" do
    test "as a meeting type's calendar", ctx do
      insert(:meeting_type,
        user: ctx.user,
        calendar_integration: ctx.integration,
        target_calendar_id: "team"
      )

      refuse_update()

      assert {:discard, "Authentication failed"} = write("update", booked_into(ctx, "team"))
      assert flagged?(ctx)
    end

    for {recorded, path} <- [
          {"by its id", "work"},
          {"by the provider's name for it", "primary"},
          {"by none", nil}
        ] do
      test "as the default, recorded #{recorded}", ctx do
        refuse_update()

        assert {:discard, "Authentication failed"} =
                 write("update", booked_into(ctx, unquote(path)))

        assert flagged?(ctx)
      end
    end

    test "or when the calendar list does not say which one is the account's main one" do
      integration =
        insert(:calendar_integration,
          provider: "google",
          default_booking_calendar_id: "work",
          calendar_list: []
        )

      ctx = %{user: integration.user, integration: integration}
      refuse_update()

      assert {:discard, "Authentication failed"} = write("update", booked_into(ctx, "primary"))
      assert flagged?(ctx)
    end
  end
end
