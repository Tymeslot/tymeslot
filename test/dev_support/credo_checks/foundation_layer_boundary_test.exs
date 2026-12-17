Code.require_file(
  "dev_support/credo_checks/foundation_layer_boundary.ex",
  Path.join(__DIR__, "../../..")
)

defmodule CredoChecks.FoundationLayerBoundaryTest do
  use Credo.Test.Case, async: true

  alias CredoChecks.FoundationLayerBoundary

  @moduletag :dev_support

  @infrastructure_file "lib/tymeslot/infrastructure/some_helper.ex"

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
end
