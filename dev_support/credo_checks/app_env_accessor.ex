defmodule CredoChecks.AppEnvAccessor do
  @moduledoc """
  Flags runtime reads of application env in Core's `lib/` that bypass
  `Tymeslot.AppEnv`.

  `Application.get_env/2,3`, `fetch_env/2` and `fetch_env!/2` read the
  node-wide env every test shares, so a test that needs a different value has
  to write it for the whole node and run `async: false`. `Tymeslot.AppEnv`
  mirrors those three functions and also honours a test's own override
  (`Tymeslot.ConfigTestHelpers.with_scoped_config/2,3`), which reaches only the
  processes working for that test. An override does nothing for a read that
  bypasses the accessor, and the test then runs against the node-wide value
  without saying so; this check keeps every read where an override can reach
  it.

  `Application.compile_env/3` is untouched: it is fixed at compile time and no
  test can override it either way. So is a read of another application's env
  (`Application.fetch_env!(:phoenix, :gzippable_exts)`): a scoped override
  covers only `:tymeslot`, so the accessor would gain it nothing.

  ## Scoping decision

  Only Core's `lib/` is checked. `lib/tymeslot/app_env.ex` is the accessor
  itself, and `lib/mix/` holds Mix tasks, which never run inside a test's
  process tree. Test files and any path containing `tymeslot_saas` are
  skipped, as in the other Core-only checks in this directory. Credo reads
  only `.ex` and `.exs` files, so a read in a `.heex` template goes unchecked:
  keep templates on `AppEnv` by hand, or read the value in the component.

  ## Examples

      # Bad: a scoped override never reaches this read
      def timeout_ms, do: Application.get_env(:tymeslot, :calendar_timeout_ms, 10_000)

      # Good
      def timeout_ms, do: Tymeslot.AppEnv.get_env(:tymeslot, :calendar_timeout_ms, 10_000)
  """

  use Credo.Check,
    base_priority: :high,
    category: :warning,
    explanations: [
      check: """
      Read application env in Core's `lib/` through `Tymeslot.AppEnv`
      (`get_env/2,3`, `fetch_env/2`, `fetch_env!/2`), not `Application`, so a
      test's scoped override reaches the read.
      """
    ]

  alias Credo.Code
  alias Credo.IssueMeta
  alias Credo.SourceFile

  @reads [:get_env, :fetch_env, :fetch_env!]

  @doc false
  @impl Credo.Check
  @spec run(SourceFile.t(), keyword()) :: list()
  def run(%SourceFile{} = source_file, params) do
    if excluded?(source_file.filename) do
      []
    else
      issue_meta = IssueMeta.for(source_file, params)
      Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    end
  end

  defp excluded?(filename) do
    not lib_file?(filename) or String.ends_with?(filename, "lib/tymeslot/app_env.ex") or
      String.contains?(filename, "lib/mix/") or String.contains?(filename, "tymeslot_saas") or
      test_file?(filename)
  end

  defp lib_file?(filename) do
    String.starts_with?(filename, "lib/") or String.contains?(filename, "/lib/")
  end

  defp test_file?(filename) do
    String.contains?(filename, "/test/") or String.starts_with?(filename, "test/") or
      String.ends_with?(filename, "_test.exs")
  end

  # A piped read takes its application from the left-hand side. The call is
  # judged here and left out of the returned node, so the walk does not visit
  # it a second time as a direct read.
  defp traverse(
         {:|>, pipe_meta, [app, {{:., _, [{:__aliases__, _, [:Application]}, fun]}, meta, _}]},
         issues,
         issue_meta
       )
       when fun in @reads do
    {{:|>, pipe_meta, [app]}, add_issue(issues, app, fun, meta, issue_meta)}
  end

  defp traverse(
         {{:., _, [{:__aliases__, _, [:Application]}, fun]}, meta, [app | _]} = ast,
         issues,
         issue_meta
       )
       when fun in @reads do
    {ast, add_issue(issues, app, fun, meta, issue_meta)}
  end

  defp traverse(ast, issues, _issue_meta), do: {ast, issues}

  defp add_issue(issues, app, _fun, _meta, _issue_meta) when is_atom(app) and app != :tymeslot,
    do: issues

  defp add_issue(issues, _app, fun, meta, issue_meta) do
    issue =
      format_issue(issue_meta,
        message:
          "Read application env through `Tymeslot.AppEnv.#{fun}`, not `Application.#{fun}`, " <>
            "so a test's scoped override reaches it.",
        line_no: meta[:line],
        trigger: "Application.#{fun}"
      )

    [issue | issues]
  end
end
