defmodule CredoChecks.FoundationLayerBoundary do
  @moduledoc """
  Flags foundation code that names a domain context.

  `lib/tymeslot/infrastructure/`, `lib/tymeslot/security/` and
  `lib/tymeslot/utils/` are the layer every context is built on: HTTP, caches,
  circuit breakers, encryption, rate limiting, validation helpers. A module
  there that names a context ties the foundation to the product built on it,
  so the two can no longer change apart and the dependency graph closes into
  one loop through every context that uses the foundation.

  ## Flagged

  In a file under one of the `:paths`, any module in the `Tymeslot` or
  `TymeslotSaas` namespace that is not foundation itself: an `alias`,
  `import`, `use` or `require`, a qualified call, a struct, a typespec or a
  bare module name passed as a value.

  ## Not flagged

  - The modules in `:foundation_modules` and `:local_foundation_modules`, and
    every module below one: the three directories themselves, the modules
    they are built from (`Tymeslot.Repo`, `Tymeslot.AppEnv`, `Tymeslot.Clock`
    and the like) and the names of processes the application starts
    (`Tymeslot.PubSub`, `Tymeslot.Finch`).
  - The web layer, which `CredoChecks.DomainLayerBoundary` covers.
  - Comments, `@moduledoc` and `@doc`, since the check walks the AST.
  - Calls through an alias: the `alias` line is reported once, and removing
    it is the fix.

  ## The allowlist

  `:allowed` lists the references that predate the check, one
  `{filename_substring, [context]}` entry per file, each context also
  covering the modules below it. It only shrinks: an entry naming a context
  the file no longer references is itself reported, so a fixed reference
  cannot stay listed, and a new one cannot be added without editing the list
  where review sees it.

      {CredoChecks.FoundationLayerBoundary,
       [allowed: [{"lib/tymeslot/security/account_standing.ex", [Tymeslot.Auth]}]]}

  ## Fix

  Move the code that needs the context up into the context, or into a module
  above both, and have it call down; or pass what the foundation needs in
  (a module name through config, a list through a start argument).

  Tests and scripts are exempt.
  """

  use Credo.Check,
    base_priority: :normal,
    category: :design,
    param_defaults: [
      paths: ["lib/tymeslot/infrastructure/", "lib/tymeslot/security/", "lib/tymeslot/utils/"],
      foundation_modules: [
        Tymeslot.Infrastructure,
        Tymeslot.Security,
        Tymeslot.Utils,
        Tymeslot.Timezones,
        Tymeslot.Features,
        Tymeslot.Mailer,
        Tymeslot.AppEnv,
        Tymeslot.Clock,
        Tymeslot.ProcessScope,
        Tymeslot.Repo,
        Tymeslot.PubSub,
        Tymeslot.Finch,
        Tymeslot.TaskSupervisor
      ],
      local_foundation_modules: [],
      allowed: []
    ],
    explanations: [
      check: """
      Infrastructure, security and utility code sits below every context and
      must not name one. Move the code that needs the context into it, or
      pass what the foundation needs in.
      """,
      params: [
        paths: "Filename substrings of the foundation directories the check applies to.",
        foundation_modules:
          "Modules foundation code may name; each also allows every module below it.",
        local_foundation_modules:
          "Further foundation modules of one repo, added to `:foundation_modules`.",
        allowed:
          "References that predate the check: `{filename_substring, [context]}` entries. " <>
            "An entry the file no longer needs is reported."
      ]
    ]

  alias Credo.Check.Params
  alias Credo.IssueMeta
  alias Credo.SourceFile

  @namespaces [:Tymeslot, :TymeslotSaas]

  @doc false
  @impl Credo.Check
  @spec run(SourceFile.t(), keyword()) :: list()
  def run(%SourceFile{filename: filename} = source_file, params) do
    if in_scope?(filename, Params.get(params, :paths, __MODULE__)) do
      foundation =
        (Params.get(params, :foundation_modules, __MODULE__) ++
           Params.get(params, :local_foundation_modules, __MODULE__))
        |> Enum.map(&Module.split/1)

      allowed = allowed_for(filename, Params.get(params, :allowed, __MODULE__))
      issue_meta = IssueMeta.for(source_file, params)

      references =
        source_file
        |> Credo.Code.prewalk(&traverse(&1, &2, foundation), [])
        |> Enum.reverse()

      reference_issues(references, allowed, issue_meta) ++
        stale_issues(references, allowed, issue_meta)
    else
      []
    end
  end

  defp in_scope?(filename, paths) do
    Enum.any?(paths, &String.contains?(filename, &1)) and not exempt?(filename)
  end

  defp exempt?(filename) do
    String.ends_with?(filename, ".exs") or String.starts_with?(filename, "test/") or
      String.contains?(filename, "/test/")
  end

  defp allowed_for(filename, allowed) do
    for {fragment, contexts} <- allowed,
        String.contains?(filename, fragment),
        context <- contexts,
        uniq: true,
        do: Module.split(context)
  end

  # `alias Tymeslot.{Auth, Polls}` names each entry, not the base, so the walk
  # goes on into the full names.
  defp traverse({{:., _, [{:__aliases__, _, base}, :{}]}, _, entries}, acc, _foundation) do
    names = for {:__aliases__, meta, rest} <- entries, do: {:__aliases__, meta, base ++ rest}
    {names, acc}
  end

  defp traverse({:__aliases__, meta, [namespace | _rest] = segments} = ast, acc, foundation)
       when namespace in @namespaces do
    names = Enum.map(segments, &to_string/1)

    if Enum.any?(foundation, &List.starts_with?(names, &1)),
      do: {ast, acc},
      else: {ast, [{names, meta[:line]} | acc]}
  end

  defp traverse(ast, acc, _foundation), do: {ast, acc}

  defp reference_issues(references, allowed, issue_meta) do
    references
    |> Enum.reject(fn {names, _line} -> Enum.any?(allowed, &List.starts_with?(names, &1)) end)
    |> Enum.uniq()
    |> Enum.map(fn {names, line} ->
      name = Enum.join(names, ".")

      format_issue(issue_meta,
        message:
          "`#{name}` is a domain module, and foundation code may not depend on it. " <>
            "Move the code that needs it up, or pass what it provides in.",
        line_no: line,
        trigger: name
      )
    end)
  end

  defp stale_issues(references, allowed, issue_meta) do
    for context <- allowed,
        not Enum.any?(references, fn {names, _line} -> List.starts_with?(names, context) end) do
      name = Enum.join(context, ".")

      format_issue(issue_meta,
        message:
          "This file no longer names `#{name}`; remove it from the check's `:allowed` list " <>
            "in .credo.exs.",
        line_no: 1,
        trigger: name
      )
    end
  end
end
