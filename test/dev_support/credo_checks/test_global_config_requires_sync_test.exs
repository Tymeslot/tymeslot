Code.require_file(
  "dev_support/credo_checks/test_global_config_requires_sync.ex",
  Path.join(__DIR__, "../../..")
)

defmodule CredoChecks.TestGlobalConfigRequiresSyncTest do
  use Credo.Test.Case, async: false

  alias CredoChecks.TestGlobalConfigRequiresSync

  @moduletag :dev_support
  @moduletag sync: :app_env

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  describe "flagged cases" do
    for {call, label} <- [
          {"with_config(:tymeslot, :docs_url, \"/docs\")", "with_config"},
          {"setup_config(:tymeslot, :docs_url, \"/docs\")", "setup_config"},
          {"Application.put_env(:tymeslot, :docs_url, \"/docs\")", "Application.put_env"},
          {"Application.delete_env(:tymeslot, :docs_url)", "Application.delete_env"}
        ] do
      test "flags #{label} while async: true" do
        """
        defmodule Tymeslot.Docs.SomeConfigTest do
          use Tymeslot.DataCase, async: true

          setup do
            #{unquote(call)}
            :ok
          end
        end
        """
        |> to_source_file("test/tymeslot/docs/some_config_test.exs")
        |> run_check(TestGlobalConfigRequiresSync, templates: [])
        |> assert_issue(fn issue ->
          assert issue.trigger == "async: true"
          assert issue.message =~ unquote(label)
        end)
      end
    end

    test "flags a module using a template that writes application env, while async: true" do
      """
      defmodule Tymeslot.Docs.TemplateConfigTest do
        use Tymeslot.HttpTransportCase, async: true
      end
      """
      |> to_source_file("test/tymeslot/docs/template_config_test.exs")
      |> run_check(TestGlobalConfigRequiresSync, templates: [Tymeslot.HttpTransportCase])
      |> assert_issue(fn issue -> assert issue.message =~ "Tymeslot.HttpTransportCase" end)
    end
  end

  describe "accepted cases" do
    test "accepts setup_config when async: false" do
      """
      defmodule Tymeslot.Docs.SyncConfigTest do
        use Tymeslot.DataCase, async: false

        setup do
          setup_config(:tymeslot, :docs_url, "/docs")
          :ok
        end
      end
      """
      |> to_source_file("test/tymeslot/docs/sync_config_test.exs")
      |> run_check(TestGlobalConfigRequiresSync, templates: [])
      |> refute_issues()
    end

    test "accepts an opted-out module while async: true" do
      """
      defmodule Tymeslot.Docs.OptedOutConfigTest do
        # credo:global-config-safe — no other module reads :docs_test_only
        use Tymeslot.DataCase, async: true

        setup do
          setup_config(:tymeslot, :docs_test_only, true)
          :ok
        end
      end
      """
      |> to_source_file("test/tymeslot/docs/opted_out_config_test.exs")
      |> run_check(TestGlobalConfigRequiresSync, templates: [])
      |> refute_issues()
    end
  end
end
