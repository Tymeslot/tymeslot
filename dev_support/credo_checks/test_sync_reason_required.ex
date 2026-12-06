defmodule CredoChecks.TestSyncReasonRequired do
  @moduledoc """
  Requires every test module to declare `async:`, and every `async: false`
  module to say why with `@moduletag sync: <reason>`.

  ExUnit runs all async modules first, then the sync ones one at a time on a
  single core, so each sync module adds its whole duration to every run of
  the suite. Leaving `async:` out makes a module sync silently, and an
  unexplained `async: false` gets copied into the next test written beside
  it. Naming the reason keeps the sync set honest, and each kind of shared
  state easy to find and work down: `mix test --only sync` runs the whole sync
  set, and `--only sync:app_env` the modules giving that reason alone.

  The reasons are the `sync_reasons/0` list of `Tymeslot.Test.TagTaxonomy`;
  a module with several gives a list, `@moduletag sync: [:meck, :app_env]`.
  An `async: true` module carrying a `sync` tag is flagged too, since the tag
  would then describe a constraint the module does not have.

  ## Examples

      # Bad: sync by omission
      defmodule Tymeslot.BillingTest do
        use Tymeslot.DataCase
      end

      # Bad: sync with no stated reason
      defmodule Tymeslot.BillingTest do
        use Tymeslot.DataCase, async: false
      end

      # Good
      defmodule Tymeslot.BillingTest do
        use Tymeslot.DataCase, async: false

        @moduletag sync: :meck
      end
  """

  use Credo.Check,
    base_priority: :high,
    category: :warning,
    param_defaults: [reasons: nil],
    explanations: [
      check: """
      A test module must pass `async:` to the case template it uses, and an
      `async: false` module must carry `@moduletag sync: <reason>` with a
      reason from `Tymeslot.Test.TagTaxonomy.sync_reasons/0`.
      """
    ]

  alias Credo.Code
  alias Credo.IssueMeta
  alias Credo.SourceFile
  alias Tymeslot.Test.TagTaxonomy

  @doc false
  @impl Credo.Check
  @spec run(SourceFile.t(), keyword()) :: list()
  def run(%SourceFile{} = source_file, params) do
    if test_file?(source_file.filename) do
      issue_meta = IssueMeta.for(source_file, params)
      reasons = Params.get(params, :reasons, __MODULE__) || TagTaxonomy.sync_reasons()
      Code.prewalk(source_file, &traverse(&1, &2, issue_meta, reasons))
    else
      []
    end
  end

  defp test_file?(filename) do
    segments = Path.split(filename)
    String.ends_with?(filename, "_test.exs") and "test" in segments and not support?(segments)
  end

  defp support?(segments) do
    segments |> Enum.chunk_every(2, 1, :discard) |> Enum.any?(&(&1 == ["test", "support"]))
  end

  defp traverse({:defmodule, meta, [name, [do: body]]} = ast, issues, issue_meta, reasons) do
    if test_module?(name) do
      {ast, check_body(statements(body), meta[:line], issue_meta, reasons) ++ issues}
    else
      {ast, issues}
    end
  end

  defp traverse(ast, issues, _issue_meta, _reasons), do: {ast, issues}

  defp statements({:__block__, _meta, body}), do: body
  defp statements(single), do: [single]

  defp test_module?({:__aliases__, _, segments}) do
    segments |> List.last() |> to_string() |> String.ends_with?("Test")
  end

  defp test_module?(_name), do: false

  defp check_body(body, line_no, issue_meta, reasons) do
    tagged = sync_tag(body)

    case {async_option(body), tagged} do
      {:missing, _tagged} ->
        [issue(issue_meta, line_no, "Pass `async:` explicitly to the case template.")]

      {false, nil} ->
        [
          issue(
            issue_meta,
            line_no,
            "An `async: false` module needs `@moduletag sync: <reason>`."
          )
        ]

      {false, given} ->
        unknown_reasons(given, reasons, issue_meta, line_no)

      {_async, nil} ->
        []

      {_async, _given} ->
        [issue(issue_meta, line_no, "An async module must not carry a `sync` tag.")]
    end
  end

  # The `async:` value given to the first `use` that passes one; `:missing`
  # when no `use` does. A value other than a literal boolean (a module
  # attribute, say) is accepted as declared.
  defp async_option(body) do
    found =
      Enum.find_value(body, fn
        {:use, _meta, [_module, opts]} when is_list(opts) ->
          if Keyword.has_key?(opts, :async), do: {:async, Keyword.fetch!(opts, :async)}

        _other ->
          nil
      end)

    case found do
      {:async, async} -> async
      nil -> :missing
    end
  end

  defp sync_tag(body) do
    Enum.find_value(body, fn
      {:@, _, [{:moduletag, _, [opts]}]} when is_list(opts) -> Keyword.get(opts, :sync)
      _other -> nil
    end)
  end

  defp unknown_reasons(given, reasons, issue_meta, line_no) do
    case List.wrap(given) -- reasons do
      [] ->
        []

      unknown ->
        [
          issue(
            issue_meta,
            line_no,
            "Unknown sync reason #{inspect(unknown)}; " <>
              "use one of Tymeslot.Test.TagTaxonomy.sync_reasons/0."
          )
        ]
    end
  end

  defp issue(issue_meta, line_no, message) do
    format_issue(issue_meta, message: message, line_no: line_no, trigger: "use")
  end
end
