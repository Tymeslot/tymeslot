defmodule Tymeslot.Infrastructure.AdminAlertsDependencyTest do
  use ExUnit.Case, async: false

  @moduletag :infrastructure
  @moduletag :unit
  # `Mix.Task.rerun/2` resets the node-wide record of which Mix tasks have run.
  @moduletag sync: :global_state

  import ExUnit.CaptureIO

  # Circuit breakers, metrics and the HTTP client report through the
  # dispatcher. If it could reach the email worker, they would depend on the
  # email pipeline, and through it on nearly the whole application. Delivery
  # is reached only through the configured `:admin_alerts_impl`.
  @dispatcher "lib/tymeslot/infrastructure/admin_alerts.ex"
  @email_worker "lib/tymeslot/workers/email_worker.ex"

  test "the admin alert dispatcher cannot reach the email worker" do
    output =
      capture_io(fn ->
        Mix.Task.rerun("xref", [
          "graph",
          "--no-compile",
          "--source",
          @dispatcher,
          "--sink",
          @email_worker
        ])
      end)

    # With no path between them xref prints the source alone; otherwise it
    # prints every path, which names the dependency that closed the gap.
    assert String.split(output, "\n", trim: true) == [@dispatcher], output
  end
end
