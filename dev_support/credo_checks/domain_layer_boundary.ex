defmodule CredoChecks.DomainLayerBoundary do
  @moduledoc """
  Flags domain modules that name a module of the web layer.

  The web layer depends on the domain, never the other way round. A domain
  module that formats, validates or builds something through a `TymeslotWeb`
  module has found logic in the wrong layer: what both layers need belongs in
  the domain, where the web layer may call it. It is the counterpart of
  `CredoChecks.WebLayerBoundary`.

  ## Flagged

  In files under `lib/tymeslot/` and `lib/tymeslot_saas/`, any module in the
  `TymeslotWeb` or `TymeslotSaasWeb` namespace, `TymeslotWeb` itself included:
  an `alias`, `import`, `use` or `require`, a qualified call, a struct, a
  typespec or a bare module name passed as a value.

  ## Not flagged

  - The modules in `:allowed_modules` and any module below one: the Gettext
    backends, which domain code translates its messages through, and the
    endpoint, which generates URLs and disconnects live sockets.
  - Each repo's `application.ex`, which starts the web layer's processes.
  - Comments, `@moduledoc` and `@doc`, since the check walks the AST.
  - Calls through an alias: the `alias` line is reported once, and removing it
    is the fix.

  An `:allowed` param (list of filename substrings) exempts a reviewed
  exception:

      {CredoChecks.DomainLayerBoundary, [allowed: ["lib/tymeslot/some/exception.ex"]]}

  ## Examples

      # Bad: an email template formatting through a web helper
      alias TymeslotWeb.Helpers.DateFormat

      # Good: the formatter lives in the domain
      alias Tymeslot.Utils.LocaleFormat
  """

  use Credo.Check,
    base_priority: :normal,
    category: :design,
    param_defaults: [
      allowed: [],
      allowed_modules: [TymeslotWeb.Endpoint, TymeslotWeb.Gettext, TymeslotSaasWeb.Gettext]
    ],
    explanations: [
      check: """
      Domain modules must not use the web layer, apart from the Gettext
      backend and the endpoint. Move what both layers need into the domain.
      """,
      params: [
        allowed: "List of filename substrings exempt from the check.",
        allowed_modules:
          "Web modules domain code may name; each also allows every module below it."
      ]
    ]

  alias Credo.Check.Params
  alias Credo.IssueMeta
  alias Credo.SourceFile

  @domain_dirs ["lib/tymeslot/", "lib/tymeslot_saas/"]
  @application_files Enum.map(@domain_dirs, &(&1 <> "application.ex"))
  @web_namespaces [:TymeslotWeb, :TymeslotSaasWeb]

  @doc false
  @impl Credo.Check
  @spec run(SourceFile.t(), keyword()) :: list()
  def run(%SourceFile{filename: filename} = source_file, params) do
    if in_scope?(filename, Params.get(params, :allowed, __MODULE__)) do
      allowed_modules =
        params |> Params.get(:allowed_modules, __MODULE__) |> Enum.map(&Module.split/1)

      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, {issue_meta, allowed_modules}))
    else
      []
    end
  end

  defp in_scope?(filename, allowed) do
    contains_any?(filename, @domain_dirs) and
      not contains_any?(filename, @application_files ++ allowed)
  end

  defp contains_any?(filename, parts), do: Enum.any?(parts, &String.contains?(filename, &1))

  # `alias TymeslotWeb.{Endpoint, Router}` names each entry, not the base, so
  # the walk goes on into the full names.
  defp traverse({{:., _, [{:__aliases__, _, base}, :{}]}, _, entries}, issues, _ctx) do
    names = for {:__aliases__, meta, rest} <- entries, do: {:__aliases__, meta, base ++ rest}
    {names, issues}
  end

  defp traverse({:__aliases__, meta, [namespace | _rest] = segments} = ast, issues, ctx)
       when namespace in @web_namespaces do
    {issue_meta, allowed_modules} = ctx
    names = Enum.map(segments, &to_string/1)

    if Enum.any?(allowed_modules, &List.starts_with?(names, &1)),
      do: {ast, issues},
      else: {ast, [issue(issue_meta, Enum.join(names, "."), meta[:line]) | issues]}
  end

  defp traverse(ast, issues, _ctx), do: {ast, issues}

  defp issue(issue_meta, name, line) do
    format_issue(issue_meta,
      message: "`#{name}` is in the web layer; move what the domain needs of it into the domain.",
      line_no: line,
      trigger: name
    )
  end
end
