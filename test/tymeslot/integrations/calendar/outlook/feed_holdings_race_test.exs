defmodule Tymeslot.Integrations.Calendar.Outlook.FeedHoldingsRaceTest do
  @moduledoc """
  A change notification for the host's copy of a meeting and a read of the
  colleague's calendar holding a copy of it, written at once, on real
  connections staged by `Tymeslot.Test.RaceConductor` (see its moduledoc for
  why the module is synchronous and why `on_exit` deletes what it
  committed).

  Each writer decides who stands for the meeting's row, writes and files it
  under the integration cache lock, so the second decides on what the first
  committed: the host's copy keeps the row, and the colleague's is recorded
  as yielded, so a later removal of either is applied to the right copy.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :calendar
  @moduletag :integration
  @moduletag :capture_log
  @moduletag sync: :sandbox

  import Ecto.Query, only: [from: 2]
  import Tymeslot.Factory
  import Tymeslot.Test.RaceConductor, only: [race: 1, unboxed: 1]

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Outlook.FeedHoldings
  alias Tymeslot.Integrations.Calendar.Outlook.Provider, as: OutlookProvider
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.RaceConductor

  @uid "ical-standup"

  setup do
    {user, integration} =
      unboxed(fn ->
        user = insert(:user)

        integration =
          insert(:calendar_integration,
            user: user,
            provider: "outlook",
            calendar_list: [
              %{"id" => "own-default", "primary" => true, "selected" => true},
              %{
                "id" => "pat-cal",
                "selected" => true,
                "owner_name" => "Pat Principal",
                "owner_address" => "pat@example.com"
              }
            ]
          )

        {user, integration}
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(
          from(e in ProviderCalendarEventSchema,
            where: e.calendar_integration_id == ^integration.id
          )
        )

        Repo.delete_all(from(c in CalendarIntegrationSchema, where: c.user_id == ^user.id))
        Repo.delete_all(from(u in UserSchema, where: u.id == ^user.id))
      end)
    end)

    RaceConductor.attach_parking()
    %{integration: integration}
  end

  test "a notification and a shared calendar's read leave the row with the host's copy", %{
    integration: integration
  } do
    [_notification, _feed] =
      race([
        fn hold ->
          park_after_deciding(hold)

          FeedHoldings.write(integration, :notification, [
            copy(integration, "host-standup", "own-default")
          ])
        end,
        fn hold ->
          park_after_deciding(hold)

          FeedHoldings.write(integration, {:calendar, "pat-cal"}, [
            copy(integration, "pat-standup", "pat-cal")
          ])
        end
      ])

    unboxed(fn ->
      assert %{provider_calendar_id: "own-default", provider_event_id: "host-standup"} =
               Repo.get_by!(ProviderCalendarEventSchema,
                 calendar_integration_id: integration.id,
                 uid: @uid
               )

      {:ok, loaded} = CalendarIntegrationQueries.get(integration.id)
      assert loaded.graph_calendar_feeds["pat-cal"]["yielded"] == %{@uid => "pat-standup"}
    end)
  end

  test "a notification taking the row while a shared calendar removes its copy keeps the host's copy",
       %{integration: integration} do
    unboxed(fn ->
      {:ok, _written} =
        FeedHoldings.write(integration, {:calendar, "pat-cal"}, [
          copy(integration, "pat-standup", "pat-cal")
        ])
    end)

    test_pid = self()

    removal =
      Task.async(fn ->
        unboxed(fn ->
          # Parked once it has chosen the rows it stands for, before it
          # hands any over or deletes any.
          RaceConductor.arm(
            RaceConductor.park_here(test_pid),
            &(&1[:source] == "provider_calendar_events" and
                String.starts_with?(&1[:query], "SELECT") and
                &1[:query] =~ "recurring_event_id"),
            must_park: true
          )

          FeedHoldings.remove(integration, {:calendar, "pat-cal"}, [
            %{provider_event_id: "pat-standup", uid: nil}
          ])
        end)
      end)

    assert_receive {:parked, remover}, 5_000

    unboxed(fn ->
      assert {:ok, [_written]} =
               FeedHoldings.write(integration, :notification, [
                 copy(integration, "host-standup", "own-default")
               ])
    end)

    send(remover, :release)
    assert Task.await(removal) == {:ok, []}

    unboxed(fn ->
      assert %{provider_calendar_id: "own-default", provider_event_id: "host-standup"} =
               Repo.get_by!(ProviderCalendarEventSchema,
                 calendar_integration_id: integration.id,
                 uid: @uid
               )

      {:ok, loaded} = CalendarIntegrationQueries.get(integration.id)
      assert loaded.graph_calendar_feeds["pat-cal"]["yielded"] == %{}
    end)
  end

  # Parks each writer right after it has read who stands for the uid's row,
  # before it writes anything.
  defp park_after_deciding(hold) do
    RaceConductor.arm(
      hold,
      &(&1[:source] == "provider_calendar_events" and String.starts_with?(&1[:query], "SELECT") and
          &1[:query] =~ "provider_event_id"),
      must_park: true
    )
  end

  defp copy(integration, id, calendar) do
    {:ok, [event]} =
      OutlookProvider.normalise_events(
        [
          %{
            "id" => id,
            "iCalUId" => @uid,
            "type" => "singleInstance",
            "subject" => "Stand-up",
            "showAs" => "busy",
            "isAllDay" => false,
            "isCancelled" => false,
            "start" => %{"dateTime" => "2030-06-03T09:00:00.0000000", "timeZone" => "UTC"},
            "end" => %{"dateTime" => "2030-06-03T09:30:00.0000000", "timeZone" => "UTC"}
          }
        ],
        %{
          calendar_integration_id: integration.id,
          provider_calendar_id: calendar,
          synced_at: DateTime.utc_now(:microsecond)
        }
      )

    event
  end
end
