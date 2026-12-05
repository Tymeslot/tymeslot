Code.require_file(
  "dev_support/credo_checks/test_sync_reason_required.ex",
  Path.join(__DIR__, "../../..")
)

defmodule CredoChecks.TestSyncReasonRequiredTest do
  use Credo.Test.Case, async: true

  alias CredoChecks.TestSyncReasonRequired

  @moduletag :dev_support

  @path "test/tymeslot/billing_test.exs"

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  defp check(source, path \\ @path) do
    source |> to_source_file(path) |> run_check(TestSyncReasonRequired)
  end

  describe "flagged cases" do
    test "a module that leaves async: out" do
      """
      defmodule Tymeslot.BillingTest do
        use Tymeslot.DataCase

        @moduletag :payments
      end
      """
      |> check()
      |> assert_issue(fn issue -> assert issue.message =~ "explicitly" end)
    end

    test "an async: false module with no sync tag" do
      """
      defmodule Tymeslot.BillingTest do
        use Tymeslot.DataCase, async: false

        @moduletag :payments
      end
      """
      |> check()
      |> assert_issue(fn issue -> assert issue.message =~ "@moduletag sync:" end)
    end

    test "an unknown reason, alone or in a list" do
      for tag <- [":because", "[:meck, :because]"] do
        """
        defmodule Tymeslot.BillingTest do
          use Tymeslot.DataCase, async: false

          @moduletag sync: #{tag}
        end
        """
        |> check()
        |> assert_issue(fn issue -> assert issue.message =~ ":because" end)
      end
    end

    test "an async module carrying a sync tag" do
      """
      defmodule Tymeslot.BillingTest do
        use Tymeslot.DataCase, async: true

        @moduletag sync: :meck
      end
      """
      |> check()
      |> assert_issue(fn issue -> assert issue.message =~ "must not" end)
    end
  end

  describe "accepted cases" do
    test "an async module, with or without a group" do
      for opts <- ["async: true", "async: true, group: :palette"] do
        """
        defmodule Tymeslot.BillingTest do
          use Tymeslot.DataCase, #{opts}

          @moduletag :payments
        end
        """
        |> check()
        |> refute_issues()
      end
    end

    test "an async: false module with known reasons" do
      for tag <- [":meck", "[:meck, :app_env]"] do
        """
        defmodule Tymeslot.BillingTest do
          use Tymeslot.DataCase, async: false

          @moduletag :payments
          @moduletag sync: #{tag}
        end
        """
        |> check()
        |> refute_issues()
      end
    end

    test "a helper module in a test file, and files outside test/" do
      """
      defmodule Tymeslot.BillingStub do
        use GenServer
      end
      """
      |> check()
      |> refute_issues()

      """
      defmodule Tymeslot.BillingTest do
        use Tymeslot.DataCase
      end
      """
      |> check("test/support/billing_test.exs")
      |> refute_issues()
    end
  end
end
