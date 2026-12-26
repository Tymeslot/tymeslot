defmodule Tymeslot.Integrations.Calendar.WriteRefusalReleaseTest do
  @moduledoc """
  A connection that refused a booking (`WriteRefusal`) is put back into use
  once nothing books into the calendar that refused it: the last meeting type
  doing so was moved to another connection, deleted or archived. Moves within
  the connection are in `Tymeslot.Integrations.Calendar.RefusedBookingMovedTest`.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integrations

  import Tymeslot.AvailabilityTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.Primary
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Integrations.Calendar.WriteRefusal
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.OneOffEventArchiveWorker

  # The host's bookings go to `main` by default, and one meeting type's to the
  # team calendar of `refusing`, which refused one.
  setup do
    %{user: user} = create_bookable_profile(timezone: "Etc/UTC")

    main = google_integration(user, [%{id: "main", name: "Main", selected: true, primary: true}])

    refusing =
      google_integration(user, [
        %{id: "work", name: "Work", selected: true, primary: true},
        %{id: "team", name: "Team", selected: true}
      ])

    {:ok, _primary} = Primary.set_primary_calendar_integration(user.id, main.id)
    refused_by(refusing, "team")

    ctx = %{user: user, main: main, refusing: refusing}
    Map.put(ctx, :meeting_type, booking_into(ctx, "team"))
  end

  defp google_integration(user, [%{id: default_id} | _rest] = calendars) do
    insert(:calendar_integration,
      user: user,
      provider: "google",
      calendar_list: calendars,
      default_booking_calendar_id: default_id
    )
  end

  defp booking_into(ctx, calendar_id, attrs \\ []) do
    insert(
      :meeting_type,
      Keyword.merge(
        [user: ctx.user, calendar_integration: ctx.refusing, target_calendar_id: calendar_id],
        attrs
      )
    )
  end

  defp refused_by(integration, calendar_id) do
    {:ok, _flagged, _news} =
      integration |> BookingIntegrationResolver.booking_into(calendar_id) |> WriteRefusal.flag()
  end

  defp move_to_main(ctx) do
    assert {:ok, _updated} =
             MeetingTypes.update_meeting_type(ctx.meeting_type, %{
               calendar_integration_id: ctx.main.id,
               target_calendar_id: "main"
             })
  end

  defp stop_booking(:moving, ctx), do: move_to_main(ctx)

  defp stop_booking(:deleting, ctx),
    do: assert({:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.meeting_type))

  defp stop_booking(:archiving, ctx) do
    assert {:ok, _updated} =
             MeetingTypes.update_meeting_type(ctx.meeting_type, %{is_archived: true})
  end

  defp stop_booking(:finishing, ctx) do
    ctx.meeting_type |> Changeset.change(one_off: true, fixed_dates: true) |> Repo.update!()
    assert :ok = perform_job(OneOffEventArchiveWorker, %{})
    assert Repo.reload!(ctx.meeting_type).is_archived
  end

  defp refusal(ctx) do
    ctx.refusing
    |> Repo.reload!()
    |> Map.take([:needs_reauth, :reauth_cause, :writes_refused_calendar_id])
  end

  @lifted %{needs_reauth: false, reauth_cause: nil, writes_refused_calendar_id: nil}
  @standing %{
    needs_reauth: true,
    reauth_cause: :write_unauthorized,
    writes_refused_calendar_id: "team"
  }

  for way <- [:moving, :deleting, :archiving, :finishing] do
    describe "#{way} a meeting type" do
      test "puts the connection back into use when it was the last to book there", ctx do
        booking_into(ctx, "team", is_archived: true)
        booking_into(ctx, "work")

        stop_booking(unquote(way), ctx)

        assert refusal(ctx) == @lifted
      end

      test "leaves it flagged while another books there", ctx do
        booking_into(ctx, "team")

        stop_booking(unquote(way), ctx)

        assert refusal(ctx) == @standing
      end
    end
  end

  describe "the default calendar of the connection that refused" do
    setup ctx do
      refused_by(ctx.refusing, "work")

      %{
        meeting_type:
          ctx.meeting_type |> Changeset.change(target_calendar_id: "work") |> Repo.update!()
      }
    end

    test "is out of use once no meeting type books there", ctx do
      move_to_main(ctx)
      assert refusal(ctx) == @lifted
    end

    test "is in use while a meeting type names the connection alone", ctx do
      booking_into(ctx, nil)
      move_to_main(ctx)
      assert refusal(ctx) == %{@standing | writes_refused_calendar_id: "work"}
    end

    test "is in use while the host's bookings go to the connection by default", ctx do
      {:ok, _primary} = Primary.set_primary_calendar_integration(ctx.user.id, ctx.refusing.id)
      move_to_main(ctx)
      assert refusal(ctx) == %{@standing | writes_refused_calendar_id: "work"}
    end
  end

  describe "a refusal recorded without its calendar" do
    setup ctx do
      ctx.refusing
      |> Repo.reload!()
      |> Changeset.change(writes_refused_calendar_id: nil)
      |> Repo.update!()

      :ok
    end

    test "ends once nothing books into the connection", ctx do
      move_to_main(ctx)
      assert refusal(ctx) == @lifted
    end

    test "stands while anything does", ctx do
      booking_into(ctx, "work")
      move_to_main(ctx)
      assert refusal(ctx) == %{@standing | writes_refused_calendar_id: nil}
    end
  end

  test "a move that is not saved leaves the refusal standing", ctx do
    assert {:error, _invalid} =
             MeetingTypes.update_meeting_type(ctx.meeting_type, %{
               calendar_integration_id: ctx.main.id,
               target_calendar_id: "main",
               name: ""
             })

    assert refusal(ctx) == @standing
  end

  # Two moves in opposite directions would otherwise each hold the row the
  # other waits for.
  test "a move locks both connections in the same order whichever way it goes", ctx do
    away = locked_together(fn -> move_to_main(ctx) end)

    back =
      locked_together(fn ->
        assert {:ok, _updated} =
                 ctx.meeting_type
                 |> Repo.reload!()
                 |> MeetingTypes.update_meeting_type(%{
                   calendar_integration_id: ctx.refusing.id,
                   target_calendar_id: "team"
                 })
      end)

    assert away == Enum.sort([ctx.main.id, ctx.refusing.id])
    assert back == away
  end

  # The integration rows the first locking statement of `fun` takes, in order.
  defp locked_together(fun) do
    ref = TelemetryCapture.attach([[:tymeslot, :repo, :query]])
    fun.()
    ref |> locks() |> hd()
  end

  defp locks(ref) do
    receive do
      {[:tymeslot, :repo, :query], ^ref, _measurements, %{query: query, result: result}} ->
        with true <- query =~ ~r/"calendar_integrations".*FOR UPDATE/,
             {:ok, %{rows: rows}} <- result do
          [List.flatten(rows) | locks(ref)]
        else
          _other_query -> locks(ref)
        end
    after
      0 -> []
    end
  end
end
