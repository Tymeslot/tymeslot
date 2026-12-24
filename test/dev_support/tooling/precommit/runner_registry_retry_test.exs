defmodule Tymeslot.Precommit.RunnerRegistryRetryTest do
  use ExUnit.Case, async: true

  @moduletag :dev_support

  alias Tymeslot.Precommit.Runner

  describe "retry_registry/4" do
    @timeout_output "Failed to fetch record for floki from registry (using cache instead)\n:timeout\n"

    @npm_output "npm warn audit request to https://registry.npmjs.org/ failed\nnpm error audit endpoint returned an error\n"

    # Hands out the scripted results one per call, counting the calls.
    defp scripted(results) do
      {:ok, agent} = Agent.start_link(fn -> results end)

      run = fn -> Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end) end
      {run, agent}
    end

    test "retries a registry timeout until the audit passes" do
      {run, _agent} = scripted([{@timeout_output, 1}, {@timeout_output, 1}, {"ok\n", 0}])

      assert {"ok\n", 0} = Runner.retry_registry(["hex.audit"], run, 3, 0)
    end

    test "gives up after the last attempt and returns the failure" do
      {run, agent} = scripted([{@timeout_output, 1}, {@timeout_output, 1}, {@timeout_output, 1}])

      assert {@timeout_output, 1} = Runner.retry_registry(["hex.audit"], run, 3, 0)
      assert Agent.get(agent, & &1) == []
    end

    test "does not retry a failure that is not a registry timeout" do
      {run, agent} = scripted([{"vulnerable: plug 1.0\n", 1}, {"ok\n", 0}])

      assert {"vulnerable: plug 1.0\n", 1} = Runner.retry_registry(["hex.audit"], run, 3, 0)
      assert Agent.get(agent, & &1) == [{"ok\n", 0}]
    end

    test "retries npm.audit when the npm registry gives no answer" do
      {run, _agent} = scripted([{@npm_output, 1}, {"found 0 vulnerabilities\n", 0}])

      assert {"found 0 vulnerabilities\n", 0} =
               Runner.retry_registry(["npm.audit"], run, 3, 0)
    end

    test "reports an npm advisory at once" do
      advisory = "undici  <=6.0.0\nSeverity: high\n1 high severity vulnerability\n"
      {run, agent} = scripted([{advisory, 1}, {"ok\n", 0}])

      assert {^advisory, 1} = Runner.retry_registry(["npm.audit"], run, 3, 0)
      assert Agent.get(agent, & &1) == [{"ok\n", 0}]
    end

    test "never retries a step that reads no registry" do
      {run, agent} = scripted([{@npm_output, 1}, {"ok\n", 0}])

      assert {@npm_output, 1} = Runner.retry_registry(["credo", "--strict"], run, 3, 0)
      assert Agent.get(agent, & &1) == [{"ok\n", 0}]
    end
  end
end
