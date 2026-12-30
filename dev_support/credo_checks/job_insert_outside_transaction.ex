defmodule CredoChecks.JobInsertOutsideTransaction do
  @moduledoc """
  Flags a job queued with a plain `Oban.insert` inside a transaction of a repo
  Oban does not write through.

  Oban writes through `Tymeslot.Repo`. A project with a second repo holds two
  connections in production, so a plain insert inside a transaction of the
  other repo commits on its own: a rollback leaves the job behind, and the
  customer gets the email, or the worker acts, for something that never
  happened. A test suite that runs both repos on one sandbox connection cannot
  show this, as there the insert does roll back.

  The insert takes part in the transaction when it is a step of an `Ecto.Multi`
  the other repo runs (`Oban.insert(multi, name, job)`), since Oban then writes
  through the repo running the multi.

  ## Flagged

  In files under `lib/`, `Oban.insert`, `Oban.insert!` and `Oban.insert_all`
  without a multi, called or captured, within the function given to:

  - a `transaction` or `transact` call on anything but Oban's own repo:
    `repo().transaction(fn -> … end)`, `SomeQueries.transaction(fn -> … end)`;
  - `Multi.run` or `Multi.merge`;
  - a function of the same module that runs its argument in such a transaction;

  and within a function the `:called_in_transaction` param lists.

  Functions of the same module are followed from there, so an insert in a
  private helper the transaction calls is flagged too, at the insert.

  ## Scoping decision

  - **One file at a time.** An insert behind a call to another module is not
    seen. A function other modules call inside their transactions to queue a
    job belongs in `:called_in_transaction`, as `{module, function}`.
  - **The repo is judged by name.** The `:oban_repos` param names the repo Oban
    writes through (`Tymeslot.Repo`), matched in full or through an alias. Any
    other receiver, a `*Queries` module or a `repo()` helper, counts as another
    repo's, so a project with one repo has no use for this check.
  - **Every multi counts as the other repo's**, as the file does not say who
    runs it.
  - **Not flagged:** an insert after the transaction returned, `lib/mix/`, and
    test files.

  ## Examples

      # Bad: the job outlives a rollback
      SubscriptionQueries.transaction(fn ->
        subscription = write(attrs)
        Oban.insert(NoticeWorker.new(%{id: subscription.id}))
      end)

      # Good: the job is written by the repo running the transaction
      SubscriptionQueries.transaction(fn ->
        subscription = write(attrs)
        job = NoticeWorker.new(%{id: subscription.id})
        SubscriptionQueries.run_multi(Oban.insert(Multi.new(), :notice, job))
      end)
  """

  use Credo.Check,
    base_priority: :high,
    category: :warning,
    param_defaults: [oban_repos: [Tymeslot.Repo], called_in_transaction: []],
    explanations: [
      check: """
      A plain `Oban.insert` inside a transaction of a repo Oban does not write
      through survives that transaction's rollback. Add the job to an
      `Ecto.Multi` the transaction's repo runs, `Oban.insert(multi, name, job)`.
      """,
      params: [
        oban_repos: "The repo modules whose transactions a plain insert belongs to.",
        called_in_transaction:
          "`{module, function}` pairs other modules call inside another repo's transaction."
      ]
    ]

  alias Credo.Check.Params
  alias Credo.IssueMeta
  alias Credo.SourceFile

  @inserts [:insert, :insert!, :insert_all]
  @transactions [:transaction, :transact]
  @multi_steps [:run, :merge]
  @definitions [:def, :defp]

  @doc false
  @impl Credo.Check
  @spec run(SourceFile.t(), keyword()) :: list()
  def run(%SourceFile{filename: filename} = source_file, params) do
    if in_scope?(filename) do
      issue_meta = IssueMeta.for(source_file, params)
      ast = source_file |> SourceFile.ast() |> piped_into_arguments()

      ctx = %{
        oban_repos: Params.get(params, :oban_repos, __MODULE__),
        called_in_transaction: Params.get(params, :called_in_transaction, __MODULE__),
        aliases: aliases(ast)
      }

      ast
      |> flagged_inserts(ctx)
      |> Enum.map(&issue(issue_meta, &1))
    else
      []
    end
  end

  defp in_scope?(filename) do
    (String.starts_with?(filename, "lib/") or String.contains?(filename, "/lib/")) and
      not String.contains?(filename, "lib/mix/") and
      not String.starts_with?(filename, "test/") and not String.contains?(filename, "/test/")
  end

  # `a |> f(b)` as `f(a, b)`, so that every call shows all its arguments.
  defp piped_into_arguments(ast) do
    Macro.postwalk(ast, fn
      {:|>, _, [argument, {fun, meta, args}]} when is_list(args) -> {fun, meta, [argument | args]}
      other -> other
    end)
  end

  ## Which code runs inside a transaction

  defp flagged_inserts(ast, ctx) do
    definitions = definitions(ast)
    wrappers = for {key, clause} <- definitions, wrapper?(clause, ctx), do: key

    (called_in_transaction(ast, definitions, ctx) ++ transaction_bodies(ast, ctx, wrappers))
    |> follow_local_calls(definitions, MapSet.new())
    |> Enum.flat_map(&collect(&1, fn node -> insert(node) end))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # Every clause of the file's functions, as `{{name, arity}, {params, body}}`.
  defp definitions(ast) do
    collect(ast, fn
      {kind, _, [head, [{_do, _} | _] = body]} when kind in @definitions ->
        {name, params} = signature(head)
        for arity <- arities(params), do: {{name, arity}, {params, body}}

      _other ->
        []
    end)
  end

  # The bodies of the functions the param lists for a module this file defines.
  defp called_in_transaction(ast, definitions, ctx) do
    modules =
      collect(ast, fn
        {:defmodule, _, [{:__aliases__, _, segments} | _body]} -> [Module.concat(segments)]
        _other -> []
      end)

    listed = for {module, name} <- ctx.called_in_transaction, module in modules, do: name
    for {{name, _arity}, {_params, body}} <- definitions, name in listed, do: body
  end

  defp signature({:when, _, [head | _guards]}), do: signature(head)
  defp signature({name, _, params}) when is_list(params), do: {name, params}
  defp signature({name, _, _no_parentheses}), do: {name, []}

  defp arities(params) do
    defaults = Enum.count(params, &match?({:\\, _, _}, &1))
    (length(params) - defaults)..length(params)
  end

  # A function that runs one of its own parameters inside a transaction, so
  # what its callers pass it runs there too.
  defp wrapper?({params, body}, ctx) do
    names = collect(params, &variable/1)

    body
    |> transaction_bodies(ctx, [])
    |> Enum.flat_map(&(variable(&1) ++ collect(&1, fn node -> called_variable(node) end)))
    |> Enum.any?(&(&1 in names))
  end

  defp variable({name, _, context}) when is_atom(name) and is_atom(context), do: [name]
  defp variable(_other), do: []

  defp called_variable({{:., _, [{name, _, context}]}, _, _args})
       when is_atom(name) and is_atom(context),
       do: [name]

  defp called_variable(_other), do: []

  defp transaction_bodies(ast, ctx, wrappers) do
    collect(ast, fn
      {{:., _, [receiver, fun]}, _, args} when fun in @transactions and is_list(args) ->
        if oban_repo?(receiver, ctx), do: [], else: args

      {{:., _, [{:__aliases__, _, segments}, fun]}, _, args}
      when fun in @multi_steps and is_list(args) ->
        if List.last(segments) == :Multi, do: Enum.filter(args, &function?/1), else: []

      {name, _, args} when is_atom(name) and is_list(args) ->
        if {name, length(args)} in wrappers, do: Enum.filter(args, &function?/1), else: []

      _other ->
        []
    end)
  end

  defp function?({kind, _, _}), do: kind in [:fn, :&]
  defp function?(_other), do: false

  # `bodies` and the body of every function of the file they reach.
  defp follow_local_calls([], _definitions, _seen), do: []

  defp follow_local_calls(bodies, definitions, seen) do
    reached =
      bodies
      |> Enum.flat_map(&collect(&1, fn node -> local_call(node) end))
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(seen, &1))

    next = for key <- reached, {^key, {_params, body}} <- definitions, do: body

    bodies ++ follow_local_calls(next, definitions, MapSet.union(seen, MapSet.new(reached)))
  end

  defp local_call({:/, _, [{name, _, context}, arity]})
       when is_atom(name) and is_atom(context) and is_integer(arity),
       do: [{name, arity}]

  defp local_call({name, _, args}) when is_atom(name) and is_list(args),
    do: [{name, length(args)}]

  defp local_call(_other), do: []

  ## Inserts

  # With three arguments or more the first is the multi the job is added to.
  # `insert!` takes no multi.
  defp insert({:/, _, [{{:., _, [{:__aliases__, _, [:Oban]}, fun]}, meta, []}, arity]})
       when fun in @inserts and (arity < 3 or fun == :insert!),
       do: [{meta[:line], "Oban.#{fun}"}]

  defp insert({{:., _, [{:__aliases__, _, [:Oban]}, fun]}, meta, [_ | _] = args})
       when fun in @inserts and (length(args) < 3 or fun == :insert!),
       do: [{meta[:line], "Oban.#{fun}"}]

  defp insert(_other), do: []

  ## Repo names

  defp oban_repo?({:__aliases__, _, [head | rest] = segments}, ctx) do
    Enum.all?(segments, &is_atom/1) and
      Module.concat(Map.get(ctx.aliases, head, [head]) ++ rest) in ctx.oban_repos
  end

  defp oban_repo?(_other, _ctx), do: false

  # The full name behind each short one: `alias A.B`, `alias A.{B, C}` and
  # `alias A.B, as: C`.
  defp aliases(ast) do
    ast
    |> collect(fn
      {:alias, _, [{:__aliases__, _, segments}, [as: {:__aliases__, _, [short]}]]} ->
        [{short, segments}]

      {:alias, _, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, entries}]} ->
        for {:__aliases__, _, segments} <- entries, do: {List.last(segments), base ++ segments}

      {:alias, _, [{:__aliases__, _, segments}]} ->
        [{List.last(segments), segments}]

      _other ->
        []
    end)
    |> Map.new()
  end

  # What `fun` returns for every node of `ast`, joined.
  defp collect(ast, fun) do
    {_ast, found} = Macro.prewalk(ast, [], fn node, acc -> {node, [fun.(node) | acc]} end)
    found |> Enum.reverse() |> Enum.concat()
  end

  defp issue(issue_meta, {line, trigger}) do
    format_issue(issue_meta,
      message:
        "`#{trigger}` inside another repo's transaction survives its rollback; " <>
          "add the job to an `Ecto.Multi` that repo runs.",
      line_no: line,
      trigger: trigger
    )
  end
end
