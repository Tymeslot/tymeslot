Code.require_file(
  "dev_support/credo_checks/domain_layer_boundary.ex",
  Path.join(__DIR__, "../../..")
)

defmodule CredoChecks.DomainLayerBoundaryTest do
  use Credo.Test.Case, async: true

  alias CredoChecks.DomainLayerBoundary

  @moduletag :dev_support

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  defp check(body, opts \\ []) do
    {filename, params} = Keyword.pop(opts, :filename, "lib/tymeslot/emails/example.ex")

    "defmodule Example do\n#{body}\nend\n"
    |> to_source_file(filename)
    |> run_check(DomainLayerBoundary, params)
  end

  describe "flagged cases" do
    test "an alias is reported once, not again at the calls through it" do
      """
        alias TymeslotWeb.Helpers.DateFormat
        def a(date), do: DateFormat.format(date)
      """
      |> check()
      |> assert_issue(fn issue ->
        assert {issue.line_no, issue.trigger} == {2, "TymeslotWeb.Helpers.DateFormat"}
      end)
    end

    test "only the forbidden entries of a multi-alias" do
      "  alias TymeslotWeb.{Gettext, Helpers.DateFormat}"
      |> check()
      |> assert_issue(fn issue -> assert issue.trigger == "TymeslotWeb.Helpers.DateFormat" end)
    end

    test "a call on TymeslotWeb itself" do
      "  def paths, do: TymeslotWeb.static_paths()"
      |> check()
      |> assert_issue(fn issue -> assert issue.trigger == "TymeslotWeb" end)
    end

    test "a module name passed as a value" do
      "  def component, do: TymeslotWeb.Components.ExampleForm" |> check() |> assert_issue()
    end

    test "a module whose name only begins like an allowed one" do
      "  alias TymeslotWeb.GettextHelpers" |> check() |> assert_issue()
    end

    test "the endpoint" do
      """
        alias TymeslotWeb.Endpoint
        def url, do: Endpoint.url()
      """
      |> check()
      |> assert_issue(fn issue -> assert issue.trigger == "TymeslotWeb.Endpoint" end)
    end

    test "either web namespace, in either repo's domain" do
      "  alias TymeslotSaasWeb.Helpers"
      |> check(filename: "lib/tymeslot_saas/example.ex")
      |> assert_issue()
    end
  end

  describe "accepted cases" do
    test "the Gettext backends and modules below them" do
      """
        use Gettext, backend: TymeslotWeb.Gettext
        use TymeslotWeb.Gettext.Audience, :organizer
        use Gettext, backend: TymeslotSaasWeb.Gettext
      """
      |> check()
      |> refute_issues()
    end

    test "a web module named only in documentation" do
      ~s(  @moduledoc "See `TymeslotWeb.Router`.") |> check() |> refute_issues()
    end

    for filename <- [
          "lib/tymeslot_web/live/example.ex",
          "lib/tymeslot_saas_web/live/example.ex",
          "lib/tymeslot/application.ex",
          "test/tymeslot/example_test.exs"
        ] do
      test "web modules named in #{filename}" do
        "  alias TymeslotWeb.Telemetry"
        |> check(filename: unquote(filename))
        |> refute_issues()
      end
    end

    test "a file in :allowed" do
      "  alias TymeslotWeb.Telemetry" |> check(allowed: ["emails/example.ex"]) |> refute_issues()
    end

    test "a module in :allowed_modules" do
      "  alias TymeslotWeb.Telemetry"
      |> check(allowed_modules: [TymeslotWeb.Telemetry])
      |> refute_issues()
    end
  end
end
