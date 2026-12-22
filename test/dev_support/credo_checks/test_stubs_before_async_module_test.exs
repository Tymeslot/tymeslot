Code.require_file(
  "dev_support/credo_checks/test_stubs_before_async_module.ex",
  Path.join(__DIR__, "../../..")
)

defmodule CredoChecks.TestStubsBeforeAsyncModuleTest do
  use Credo.Test.Case, async: true

  alias CredoChecks.TestStubsBeforeAsyncModule

  @moduletag :dev_support

  @async_test """
  defmodule Tymeslot.WebhooksTest do
    use Tymeslot.DataCase, async: true

    @moduletag :webhooks
  end
  """

  @sync_test """
  defmodule Tymeslot.WebhooksTest do
    use Tymeslot.DataCase, async: false

    @moduletag :webhooks
  end
  """

  @stub """
  defmodule Tymeslot.WebhooksTest.DenyAccessChecker do
    def check_access(_user_id, _feature), do: {:error, :insufficient_plan}
  end
  """

  @other_stub """
  defmodule AlwaysOkResolver do
    def check_private_ip(_url, _opts), do: :ok
  end
  """

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  defp check(sources, path \\ "test/tymeslot/webhooks_test.exs") do
    sources
    |> Enum.join("\n")
    |> to_source_file(path)
    |> run_check(TestStubsBeforeAsyncModule)
  end

  describe "flagged cases" do
    test "a stub below an async test module" do
      [@async_test, @stub]
      |> check()
      |> assert_issue(fn issue ->
        assert issue.trigger == "Tymeslot.WebhooksTest.DenyAccessChecker"
        assert issue.line_no == 7
      end)
    end

    test "each of several stubs, but not the one already above" do
      [@other_stub, @async_test, @stub, String.replace(@other_stub, "AlwaysOk", "Private")]
      |> check()
      |> assert_issues(fn issues ->
        assert Enum.sort(Enum.map(issues, & &1.trigger)) == [
                 "PrivateResolver",
                 "Tymeslot.WebhooksTest.DenyAccessChecker"
               ]
      end)
    end
  end

  describe "accepted cases" do
    test "a stub above the async test module" do
      [@stub, @async_test] |> check() |> refute_issues()
    end

    test "a stub below a sync test module" do
      [@sync_test, @stub] |> check() |> refute_issues()
    end

    test "a second test module below an async one" do
      [@async_test, String.replace(@sync_test, "WebhooksTest", "WebhooksSharedTest")]
      |> check()
      |> refute_issues()
    end

    test "a stub nested inside the async test module" do
      """
      defmodule Tymeslot.WebhooksTest do
        use Tymeslot.DataCase, async: true

        defmodule DenyAccessChecker do
          def check_access(_user_id, _feature), do: {:error, :insufficient_plan}
        end
      end
      """
      |> List.wrap()
      |> check()
      |> refute_issues()
    end

    test "a file that is not a test file" do
      [@async_test, @stub] |> check("test/support/webhook_stubs.ex") |> refute_issues()
    end
  end
end
