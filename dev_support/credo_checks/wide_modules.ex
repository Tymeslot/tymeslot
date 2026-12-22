defmodule CredoChecks.WideModules do
  @moduledoc """
  Warns about modules with too many public functions.

  `CredoChecks.LargeModules` measures length alone, so a module can collect
  dozens of loosely related functions and pass. A module past
  `max_public_functions` (30) usually serves several purposes and is better
  split into focused siblings, with the context delegating to them.

  It only ever warns: the issue has exit status 0, so `mix credo --strict` and
  the precommit gate still pass, and the gate repeats the warning in its summary.

  ## What counts as a public function

  Each distinct name and arity defined with `def`, however many clauses it has.
  Left out are:

    * `defdelegate`, since a context is meant to be the single entry point to
      its domain and delegating to a sibling is how a wide one is split;
    * a function marked `@impl`, whose name and number the behaviour decides.

  A module nested in another is counted by itself.

  ## Configuration

      {CredoChecks.WideModules, max_public_functions: 30, allowed_files: []}

  A module whose public functions are one list of small, related functions may
  be listed in `allowed_files`, with the reason beside it.
  """

  use Credo.Check,
    base_priority: :low,
    category: :design,
    exit_status: 0,
    param_defaults: [max_public_functions: 30, allowed_files: []],
    explanations: [
      check: """
      Warns about modules with more public functions than the configured limit,
      without failing the run. Delegates and behaviour callbacks do not count.

      Split the module into focused siblings under the same namespace, or list
      its file in `allowed_files` in `.credo.exs`, with the reason.
      """,
      params: [
        max_public_functions: "Over it, a warning that does not fail the run (default: 30)",
        allowed_files: "Path suffixes of files whose modules may be wider."
      ]
    ]

  alias Credo.Check.Params
  alias Credo.IssueMeta
  alias Credo.SourceFile
  alias CredoChecks.LargeModules

  @doc false
  @impl Credo.Check
  @spec run(SourceFile.t(), any) :: list()
  def run(%SourceFile{filename: filename} = source_file, params) do
    allowed = Params.get(params, :allowed_files, __MODULE__)

    if Enum.any?(allowed, &String.ends_with?(filename, &1)) do
      []
    else
      issue_meta = IssueMeta.for(source_file, params)
      limit = Params.get(params, :max_public_functions, __MODULE__)

      for {module, line_no, body} <- modules(SourceFile.ast(source_file)),
          count = count_public_functions(body),
          count > limit,
          do: issue_for(issue_meta, module, line_no, count, limit)
    end
  end

  defp modules(ast) do
    {_ast, modules} =
      Macro.prewalk(ast, [], fn
        {:defmodule, meta, [name, [{:do, body} | _]]} = node, acc ->
          {node, [{Macro.to_string(name), meta[:line], body} | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(modules)
  end

  defp count_public_functions(body) do
    {defined, callbacks, _impl?} =
      body |> definitions() |> Enum.reduce({MapSet.new(), MapSet.new(), false}, &collect/2)

    defined |> MapSet.difference(callbacks) |> MapSet.size()
  end

  # The module's own `@impl` marks and definitions in source order, including
  # those inside an `if` or a `for` at module level. A function's body, a
  # nested module and quoted code hold no functions of this module.
  defp definitions({:@, _meta, [{:impl, _, [value]}]}), do: [{:impl, value != false}]
  defp definitions({:def, _meta, [head | _body]}), do: [{:def, name_and_arity(head)}]

  defp definitions({form, _meta, _args})
       when form in [:defp, :defmacro, :defmacrop, :defdelegate],
       do: [:other]

  defp definitions({form, _meta, _args}) when form in [:defmodule, :quote, :@], do: []

  defp definitions({_form, _meta, args}) when is_list(args), do: definitions(args)
  defp definitions(list) when is_list(list), do: Enum.flat_map(list, &definitions/1)
  defp definitions({left, right}), do: definitions(left) ++ definitions(right)
  defp definitions(_leaf), do: []

  # `@impl` marks the next definition, which may be a delegate or a macro. Only
  # a function's first clause carries it, so the name is remembered for the
  # later ones.
  defp collect({:impl, impl?}, {defined, callbacks, _impl?}), do: {defined, callbacks, impl?}

  defp collect({:def, function}, {defined, callbacks, true}),
    do: {defined, MapSet.put(callbacks, function), false}

  defp collect({:def, function}, {defined, callbacks, false}),
    do: {MapSet.put(defined, function), callbacks, false}

  defp collect(:other, {defined, callbacks, _impl?}), do: {defined, callbacks, false}

  defp name_and_arity({:when, _meta, [head | _guards]}), do: name_and_arity(head)
  defp name_and_arity({name, _meta, args}) when is_list(args), do: {name, length(args)}
  defp name_and_arity({name, _meta, _context}), do: {name, 0}

  # The prefix is the one the precommit runner collects warnings by.
  defp issue_for(issue_meta, module, line_no, count, limit) do
    format_issue(issue_meta,
      message:
        "#{LargeModules.warning_prefix()} `#{module}` has #{count} public functions (warns " <>
          "over #{limit}). Split it into smaller, more focused modules, or allow it by name " <>
          "in .credo.exs with the reason.",
      line_no: line_no,
      trigger: "defmodule"
    )
  end
end
