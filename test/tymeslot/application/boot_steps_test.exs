defmodule Tymeslot.Application.BootStepsTest do
  @moduledoc """
  The start-up steps the application leaves out of the test environment, taken
  by starting it again as another environment would.

  Its supervisor is already running, so the second start is refused at the
  tree: everything before it (the configuration check, the crash and job-outcome
  handlers) has run by then, and nothing after it does. What follows the tree
  (the checks that read the admin settings, the Telegram webhook's
  registration) and the start-up checks inside it are therefore not covered.
  """

  use ExUnit.Case, async: false

  @moduletag :infrastructure
  # The handlers it attaches see every process's logs and jobs.
  @moduletag sync: [:logger, :telemetry]

  import Tymeslot.ConfigTestHelpers, only: [with_config: 3, with_scoped_config: 3]

  alias Tymeslot.Infrastructure.CrashReporter
  alias Tymeslot.Infrastructure.ErrorTracking.ObanOutcomes
  alias Tymeslot.Test.LogCapture

  setup do
    on_exit(fn ->
      CrashReporter.detach()
      ObanOutcomes.detach()
    end)

    with_scoped_config(:tymeslot, :environment, :prod)
    LogCapture.attach(scope: :test)
  end

  defp boot do
    running = Process.whereis(Tymeslot.Supervisor)
    assert {:error, {:already_started, ^running}} = Tymeslot.Application.start(:normal, [])

    Enum.map_join(LogCapture.drain(), "\n", &LogCapture.message_text(&1.msg))
  end

  defp log_handlers, do: Enum.map(:logger.get_handler_config(), & &1.module)

  defp job_outcome_handlers do
    for %{function: function} <- :telemetry.list_handlers([:oban, :job, :stop]),
        do: function |> Function.info(:module) |> elem(1)
  end

  test "process crashes and the outcomes of jobs are recorded" do
    refute CrashReporter in log_handlers()
    refute ObanOutcomes in job_outcome_handlers()

    boot()

    assert CrashReporter in log_handlers()
    assert ObanOutcomes in job_outcome_handlers()
  end

  test "job settings that would lose work are reported" do
    with_config(:tymeslot, Oban, repo: Tymeslot.Repo, testing: :manual)

    log = boot()

    assert log =~ "OBAN LIFELINE NOT CONFIGURED"
    assert log =~ "OBAN CRON SERVICE NOT CONFIGURED"
  end

  test "sound job settings are not" do
    with_config(:tymeslot, Oban,
      repo: Tymeslot.Repo,
      testing: :manual,
      lifeline: [rescue_after: {6, :hours}],
      cron: []
    )

    refute boot() =~ ~r/OBAN|Critical Oban worker/
  end
end
