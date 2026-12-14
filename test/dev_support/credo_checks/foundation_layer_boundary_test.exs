Code.require_file(
  "dev_support/credo_checks/foundation_layer_boundary.ex",
  Path.join(__DIR__, "../../..")
)

defmodule CredoChecks.FoundationLayerBoundaryTest do
  use Credo.Test.Case, async: true

  alias CredoChecks.FoundationLayerBoundary

  @moduletag :dev_support

  @infrastructure_file "lib/tymeslot/infrastructure/some_helper.ex"
  @credo_config Path.expand("../../../.credo.exs", __DIR__)

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  describe "a file under a foundation directory" do
    test "flags an alias of a domain context" do
      """
      defmodule Tymeslot.Infrastructure.SomeHelper do
        alias Tymeslot.Meetings

        def list(user), do: Meetings.list(user)
      end
      """
      |> to_source_file(@infrastructure_file)
      |> run_check(FoundationLayerBoundary)
      |> assert_issue(fn issue ->
        assert issue.trigger == "Tymeslot.Meetings"
        assert issue.line_no == 2
      end)
    end

    test "flags a module below a domain context, named in full" do
      """
      defmodule Tymeslot.Security.SomeGuard do
        def owner(id), do: Tymeslot.Auth.UserQueries.get_user(id)
      end
      """
      |> to_source_file("lib/tymeslot/security/some_guard.ex")
      |> run_check(FoundationLayerBoundary)
      |> assert_issue(fn issue -> assert issue.trigger == "Tymeslot.Auth.UserQueries" end)
    end

    test "flags a domain context inside a multi-alias" do
      """
      defmodule Tymeslot.Utils.SomeUtil do
        alias Tymeslot.{Clock, Polls}
      end
      """
      |> to_source_file("lib/tymeslot/utils/some_util.ex")
      |> run_check(FoundationLayerBoundary)
      |> assert_issue(fn issue -> assert issue.trigger == "Tymeslot.Polls" end)
    end

    test "flags a domain module given as a default value" do
      """
      defmodule Tymeslot.Infrastructure.SomeHelper do
        def mod, do: AppEnv.get_env(:tymeslot, :mod, Tymeslot.Emails.EmailService)
      end
      """
      |> to_source_file(@infrastructure_file)
      |> run_check(FoundationLayerBoundary)
      |> assert_issue(fn issue -> assert issue.trigger == "Tymeslot.Emails.EmailService" end)
    end

    test "allows the foundation itself and the modules it is built from" do
      """
      defmodule Tymeslot.Infrastructure.SomeHelper do
        alias Tymeslot.{AppEnv, Clock, Repo}
        alias Tymeslot.Infrastructure.CircuitBreaker
        alias Tymeslot.Security.Encryption
        alias Tymeslot.Utils.MapKeys

        def run, do: Phoenix.PubSub.broadcast(Tymeslot.PubSub, "topic", :message)
      end
      """
      |> to_source_file(@infrastructure_file)
      |> run_check(FoundationLayerBoundary)
      |> refute_issues()
    end

    test "leaves the web layer to the domain layer check" do
      """
      defmodule Tymeslot.Security.SomeGuard do
        use Gettext, backend: TymeslotWeb.Gettext
        def url, do: TymeslotWeb.Endpoint.url()
      end
      """
      |> to_source_file("lib/tymeslot/security/some_guard.ex")
      |> run_check(FoundationLayerBoundary)
      |> refute_issues()
    end

    test "ignores contexts named only in docs and comments" do
      """
      defmodule Tymeslot.Infrastructure.SomeHelper do
        @moduledoc "Used by `Tymeslot.Meetings` and `Tymeslot.Polls`."

        # Tymeslot.Bookings calls this too.
        def run, do: :ok
      end
      """
      |> to_source_file(@infrastructure_file)
      |> run_check(FoundationLayerBoundary)
      |> refute_issues()
    end
  end

  describe "files outside the foundation directories" do
    test "may name any context" do
      """
      defmodule Tymeslot.Bookings.SomeStep do
        alias Tymeslot.Meetings
      end
      """
      |> to_source_file("lib/tymeslot/bookings/some_step.ex")
      |> run_check(FoundationLayerBoundary)
      |> refute_issues()
    end

    test "tests are exempt" do
      """
      defmodule Tymeslot.Infrastructure.SomeHelperTest do
        alias Tymeslot.Meetings
      end
      """
      |> to_source_file("test/tymeslot/infrastructure/some_helper_test.exs")
      |> run_check(FoundationLayerBoundary)
      |> refute_issues()
    end
  end

  describe "the :allowed list" do
    test "allows a listed context in the listed file" do
      """
      defmodule Tymeslot.Security.AccountStanding do
        alias Tymeslot.Auth.UserSchema
      end
      """
      |> to_source_file("lib/tymeslot/security/account_standing.ex")
      |> run_check(FoundationLayerBoundary,
        allowed: [{"lib/tymeslot/security/account_standing.ex", [Tymeslot.Auth]}]
      )
      |> refute_issues()
    end

    test "still flags a context the entry does not list" do
      """
      defmodule Tymeslot.Security.AccountStanding do
        alias Tymeslot.Auth.UserSchema
        alias Tymeslot.Polls
      end
      """
      |> to_source_file("lib/tymeslot/security/account_standing.ex")
      |> run_check(FoundationLayerBoundary,
        allowed: [{"lib/tymeslot/security/account_standing.ex", [Tymeslot.Auth]}]
      )
      |> assert_issue(fn issue -> assert issue.trigger == "Tymeslot.Polls" end)
    end

    test "reports an entry the file no longer needs" do
      """
      defmodule Tymeslot.Security.AccountStanding do
        alias Tymeslot.Repo
      end
      """
      |> to_source_file("lib/tymeslot/security/account_standing.ex")
      |> run_check(FoundationLayerBoundary,
        allowed: [{"lib/tymeslot/security/account_standing.ex", [Tymeslot.Auth]}]
      )
      |> assert_issue(fn issue ->
        assert issue.trigger == "Tymeslot.Auth"
        assert issue.message =~ "remove it"
      end)
    end
  end

  describe "a repo's own foundation" do
    test ":paths and :local_foundation_modules apply the check to another directory" do
      source =
        """
        defmodule TymeslotSaas.Infrastructure.SomeCache do
          use Tymeslot.Infrastructure.CacheStore, table_name: :some_cache
          alias TymeslotSaas.Infrastructure.Other
          alias TymeslotSaas.Payments
        end
        """
        |> to_source_file("lib/tymeslot_saas/infrastructure/some_cache.ex")

      source
      |> run_check(FoundationLayerBoundary,
        paths: ["lib/tymeslot_saas/infrastructure/"],
        local_foundation_modules: [TymeslotSaas.Infrastructure]
      )
      |> assert_issue(fn issue -> assert issue.trigger == "TymeslotSaas.Payments" end)
    end
  end

  describe "the allowlist in .credo.exs" do
    test "names only files that exist" do
      entries = configured_allowed()

      assert entries != [], "the allowlist is empty; drop this test along with the param"

      root = Path.dirname(@credo_config)

      missing =
        for {path, _contexts} <- entries, not File.exists?(Path.join(root, path)), do: path

      assert missing == [],
             "The FoundationLayerBoundary allowlist names files that no longer exist: " <>
               "#{inspect(missing)}. Remove their entries."
    end
  end

  defp configured_allowed do
    {config, _bindings} = Code.eval_file(@credo_config)

    config
    |> Map.fetch!(:configs)
    |> Enum.find(&(&1.name == "default"))
    |> Map.fetch!(:checks)
    |> Map.fetch!(:enabled)
    |> Enum.find_value([], fn
      {FoundationLayerBoundary, opts} -> Keyword.get(opts, :allowed, [])
      _other -> nil
    end)
  end
end
