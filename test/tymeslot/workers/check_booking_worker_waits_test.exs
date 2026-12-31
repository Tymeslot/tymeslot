defmodule Tymeslot.Workers.CheckBookingWorkerWaitsTest do
  @moduledoc """
  How long the Outlook and Google booking checks wait between looks. A snooze
  costs the job no attempt, so a check that has only ever waited is still on
  its first one, and its waits are counted in `meta["snoozed"]`.

  An integration whose credentials cannot be read makes a check wait without
  asking the provider anything.
  """
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :calendar

  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Workers.CheckGoogleBookingWorker
  alias Tymeslot.Workers.CheckOutlookBookingWorker

  for {provider, worker} <- [
        {"outlook", CheckOutlookBookingWorker},
        {"google", CheckGoogleBookingWorker}
      ] do
    describe "the #{provider} check, while the integration cannot be read" do
      @worker worker

      setup do
        integration =
          insert(:calendar_integration,
            provider: unquote(provider),
            access_token_encrypted: :crypto.strong_rand_bytes(40)
          )

        assert {:error, :requires_reencryption, _row} =
                 CalendarIntegrationQueries.get(integration.id)

        %{args: %{"calendar_integration_id" => integration.id, "cause" => "notification"}}
      end

      test "waits longer each time, up to an hour", %{args: args} do
        waits =
          for snoozed <- 0..5 do
            assert {:snooze, seconds} =
                     perform_job(@worker, args, meta: %{"snoozed" => snoozed})

            seconds
          end

        assert waits == [120, 300, 900, 1800, 3600, 3600]
      end

      test "is given up after three days", %{args: args} do
        waited = %{"snoozed" => 75}

        assert {:snooze, 3600} =
                 perform_job(@worker, args, meta: waited, inserted_at: hours_ago(71))

        assert :ok = perform_job(@worker, args, meta: waited, inserted_at: hours_ago(73))
      end
    end
  end

  defp hours_ago(hours), do: DateTime.add(DateTime.utc_now(), -hours, :hour)
end
