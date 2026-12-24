defmodule CredoChecks.TestStubsBeforeAsyncModule do
  @moduledoc """
  Requires the stub modules of a test file to come before its `async: true`
  test module.

  ExUnit queues an async module the moment it is compiled and may start it at
  once, while the rest of its file is still being loaded. A stub defined below
  the test module may then not exist yet, and the test fails with an
  `UndefinedFunctionError` naming a module the file plainly defines. It takes a
  busy machine to lose that race, so the failure shows up in a full run and
  passes when the file is run alone.

  Only top-level modules matter: one nested inside the test module is compiled
  before it. A second test module below the first is fine, since neither calls
  the other, and so is a stub below an `async: false` module, which starts only
  once every file is loaded.

  ## Examples

      # Bad: the test can run before the stub exists
      defmodule Tymeslot.WebhooksTest do
        use Tymeslot.DataCase, async: true
      end

      defmodule Tymeslot.WebhooksTest.DenyAccessChecker do
        def check_access(_user_id, _feature), do: {:error, :insufficient_plan}
      end

      # Good
      defmodule Tymeslot.WebhooksTest.DenyAccessChecker do
        def check_access(_user_id, _feature), do: {:error, :insufficient_plan}
      end

      defmodule Tymeslot.WebhooksTest do
        use Tymeslot.DataCase, async: true
      end
  """

  use Credo.Check,
    base_priority: :high,
    category: :warning,
    explanations: [
      check: """
      A stub module in a test file must be defined above the file's
      `async: true` test module, which can start running before the modules
      below it are loaded.
      """
    ]

  alias Credo.Code
  alias Credo.IssueMeta
  alias Credo.SourceFile

  @doc false
  @impl Credo.Check
  @spec run(SourceFile.t(), keyword()) :: list()
  def run(%SourceFile{} = source_file, params) do
    if String.ends_with?(source_file.filename, "_test.exs") do
      issue_meta = IssueMeta.for(source_file, params)

      source_file
      |> top_level_modules()
      |> Enum.drop_while(&(not async?(&1)))
      |> Enum.reject(&test_module?/1)
      |> Enum.map(&issue(&1, issue_meta))
    else
      []
    end
  end

  defp top_level_modules(source_file) do
    {:ok, ast} = Code.ast(source_file)

    for {:defmodule, meta, [name, [do: body]]} <- statements(ast) do
      %{name: Macro.to_string(name), line_no: meta[:line], body: statements(body)}
    end
  end

  defp statements({:__block__, _meta, statements}), do: statements
  defp statements(single), do: [single]

  defp async?(%{body: body}) do
    Enum.any?(body, fn
      {:use, _meta, [_template, opts]} when is_list(opts) -> opts[:async] == true
      _other -> false
    end)
  end

  defp test_module?(%{name: name}), do: String.ends_with?(name, "Test")

  defp issue(%{name: name, line_no: line_no}, issue_meta) do
    format_issue(issue_meta,
      message:
        "Define `#{name}` above the `async: true` test module, " <>
          "which can start before the modules below it are loaded.",
      trigger: name,
      line_no: line_no
    )
  end
end
