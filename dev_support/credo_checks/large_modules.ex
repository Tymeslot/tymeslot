defmodule CredoChecks.LargeModules do
  @moduledoc """
  Detects modules with more lines of code than the soft or the hard limit.

  Large modules can be difficult to understand, maintain, and test. They often
  indicate that a module has too many responsibilities and should be broken down
  into smaller, more focused modules.

  The check has two bands, so a module that has just crossed the line can be
  split in a later change rather than blocking the one that grew it:

    * **Over `max_lines` (550):** a warning. The issue is reported with exit
      status 0, so `mix credo --strict` and the precommit gate still pass, and
      the gate repeats the warning in its summary.
    * **Over `hard_max_lines` (650):** an error that fails the run, as any other
      design issue does.

  Credo ORs the exit status of every issue it reports, which is what lets one
  check produce both a warning and an error.

  ## What counts as a line of code

  Blank lines, comment lines, `@moduledoc`, `@doc` and `@typedoc` do not count,
  so an explanation never has to be cut to bring a module under the limit.
  Everything else does, including HEEx and other strings: a line starting with
  `#` inside a heredoc is content, not a comment.

  ## Configuration

      {CredoChecks.LargeModules, max_lines: 550, hard_max_lines: 650}
  """

  use Credo.Check,
    base_priority: :low,
    category: :design,
    # Non-zero so the hard cap is actually enforced: a module over
    # `hard_max_lines` fails `mix credo --strict`. `2` matches the `:design`
    # category default that the other enforced custom checks rely on. Issues in
    # the warning band override it with 0 (see `exit_status/1`).
    exit_status: 2,
    param_defaults: [max_lines: 550, hard_max_lines: 650],
    explanations: [
      check: """
      Detects modules with more lines of code than the configured limits. Blank
      lines, comments, `@moduledoc`, `@doc` and `@typedoc` do not count.

      Over the soft limit (`max_lines`) the module is reported as a warning that
      does not fail the run; over the hard limit (`hard_max_lines`) it is an
      error. Split a module in the warning band into smaller, more focused
      modules before it reaches the hard limit.
      """,
      params: [
        max_lines: "The soft limit: over it, a warning that does not fail the run (default: 550)",
        hard_max_lines: "The hard limit: over it, an error that fails the run (default: 650)"
      ]
    ]

  alias Credo.Check.Params
  alias Credo.IssueMeta
  alias Credo.SourceFile

  # The precommit runner counts issues in the warning band by this prefix
  # (`Tymeslot.Precommit.Runner`), so keep it at the very start of the message,
  # where Credo's line wrapping cannot split it.
  @warning_prefix "Soft limit:"

  @doc_attributes [:moduledoc, :doc, :typedoc]

  @doc false
  @spec warning_prefix() :: String.t()
  def warning_prefix, do: @warning_prefix

  @doc false
  @impl Credo.Check
  @spec run(SourceFile.t(), any) :: list()
  def run(%SourceFile{} = source_file, params) do
    issue_meta = IssueMeta.for(source_file, params)

    limits = %{
      soft: Params.get(params, :max_lines, __MODULE__),
      hard: Params.get(params, :hard_max_lines, __MODULE__)
    }

    line_count = count_code_lines(source_file)

    case band(line_count, limits) do
      nil -> []
      band -> [issue_for(issue_meta, band, line_count, extract_module_name(source_file), limits)]
    end
  end

  defp count_code_lines(source_file) do
    ignored = source_file |> SourceFile.source() |> ignored_lines()

    source_file
    |> SourceFile.lines()
    |> Enum.count(fn {line_no, line} ->
      String.trim(line) != "" and not MapSet.member?(ignored, line_no)
    end)
  end

  # The line numbers holding only a comment or documentation. Both come from
  # the parser, so a `#` line inside a heredoc is never taken for a comment.
  defp ignored_lines(source) do
    {:ok, ast, comments} =
      Code.string_to_quoted_with_comments(source,
        literal_encoder: &{:ok, {:__block__, &2, [&1]}},
        token_metadata: true,
        unescape: false,
        emit_warnings: false
      )

    lines = String.split(source, "\n")

    # A comment after code shares its line with it, and that line counts.
    comment_lines =
      for %{line: line_no} <- comments,
          lines |> Enum.at(line_no - 1) |> String.trim_leading() |> String.starts_with?("#"),
          do: line_no

    MapSet.new(comment_lines ++ doc_lines(ast))
  end

  defp doc_lines(ast) do
    {_ast, doc_lines} =
      Macro.prewalk(ast, [], fn
        {:@, meta, [{name, _, [value]}]} = node, acc when name in @doc_attributes ->
          {node, Enum.to_list(meta[:line]..last_line(value)) ++ acc}

        node, acc ->
          {node, acc}
      end)

    doc_lines
  end

  # The last line of a doc attribute's value. The AST gives where a string
  # starts, so its end follows from the newlines in it; a heredoc's text starts
  # on the line after its opening delimiter and ends with a newline.
  defp last_line(value) do
    {_value, last_line} =
      Macro.prewalk(value, 0, fn
        {_form, meta, args} = node, acc ->
          {node,
           Enum.max([acc, meta[:line] || 0, meta[:closing][:line] || 0, text_end(meta, args)])}

        node, acc ->
          {node, acc}
      end)

    last_line
  end

  defp text_end(meta, args) when is_list(args) do
    newlines = args |> Enum.filter(&is_binary/1) |> Enum.map(&newlines/1) |> Enum.sum()
    # Only a heredoc's metadata carries `:indentation`.
    opening_line = if Keyword.has_key?(meta, :indentation), do: 1, else: 0

    (meta[:line] || 0) + newlines + opening_line
  end

  defp text_end(_meta, _args), do: 0

  defp newlines(text), do: text |> String.graphemes() |> Enum.count(&(&1 == "\n"))

  defp band(line_count, %{hard: hard}) when line_count > hard, do: :error
  defp band(line_count, %{soft: soft}) when line_count > soft, do: :warning
  defp band(_line_count, _limits), do: nil

  defp extract_module_name(%SourceFile{} = source_file) do
    # `SourceFile.ast/1` returns the AST itself and raises when it is missing.
    case SourceFile.ast(source_file) do
      {:defmodule, _, [{:__aliases__, _, module_parts}, _]} ->
        Enum.map_join(module_parts, ".", &to_string/1)

      _other ->
        module_name_from_filename(source_file)
    end
  rescue
    _other -> module_name_from_filename(source_file)
  end

  defp module_name_from_filename(%SourceFile{filename: filename}) do
    filename |> Path.basename() |> Path.rootname() |> Macro.camelize()
  end

  defp issue_for(issue_meta, band, line_count, module_name, limits) do
    format_issue(issue_meta,
      message: message(band, line_count, module_name, limits),
      line_no: 1,
      trigger: "defmodule",
      exit_status: exit_status(band)
    )
  end

  defp message(:warning, line_count, module_name, %{soft: soft, hard: hard}) do
    "#{@warning_prefix} `#{module_name}` has #{line_count} lines of code (warns over " <>
      "#{soft}, fails over #{hard}). Split it into smaller, more focused modules, or file a deferred/ " <>
      "ticket to do so."
  end

  defp message(:error, line_count, module_name, %{hard: hard}) do
    "Module `#{module_name}` has #{line_count} lines of code, which exceeds the hard " <>
      "limit of #{hard}. Break this module into smaller, more focused modules."
  end

  defp exit_status(:warning), do: 0
  # nil falls through to the check's own exit status, so a configured override
  # in .credo.exs still applies to the hard limit.
  defp exit_status(:error), do: nil
end
