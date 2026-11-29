defmodule Tymeslot.GettextAudience.Graph do
  @moduledoc """
  The call graph of a set of compiled modules, with the gettext domains each
  function names, read from the modules' Erlang abstract code.

  Gettext's `d*` macros compile to `Gettext.dpgettext/5` and
  `Gettext.dpngettext/7` with the domain as a literal binary; the bare macros
  (`gettext/1`, `pgettext/2`, `ngettext/3`) pass the atom `:default` instead,
  and the `Gettext.gettext/2` family takes no domain at all. All of those are
  recorded, the latter two as `"default"`, so a function's domains are readable
  from its compiled form, on every branch, without rendering anything. A
  Gettext call whose domain is any other expression marks the function as
  dynamic, since no domain can be recorded for it.

  Edges come from:

  - remote and local calls, and function captures (HEEx compiles `<.comp>` and
    `<Mod.comp>` to captures);
  - a module literal naming a live component, a LiveView, or an implementation
    of one of the app's own behaviours (a journey's fact, navigator or voice,
    a field validator, the booking submitter, the demo provider), which
    stands for an edge to each callback it exports (`<.live_component
    module={X}>`, `live_render(socket, X)`, a journey's list of facts and a
    validator picked by field type all hand the module over as data);
  - a literal `{Mod, :fun}` or `{Mod, :fun, args}` tuple, which stands for an
    edge to every exported arity of `Mod.fun` (dispatch tables).

  Each module's `TymeslotWeb.Gettext.Audience` declaration is read from the
  same beam, into `audiences`, so a caller never has to load thousands of
  modules to ask for it.

  A call inside a closure belongs to the enclosing function, and a
  `defoverridable` body is folded into the function that wraps it. Only calls
  into the given modules are recorded. Not followed: `apply/2,3` and calls on a
  variable module, `Function.capture/3`, registry and PubSub dispatch, protocol
  implementations, and behaviour callbacks a framework invokes on a module it
  was not handed as a literal. Literals of modules implementing any other
  behaviour are not expanded: the app's provider registries name every
  calendar and video provider, and expanding them would read every
  provider's dashboard-only connection messages as reachable from wherever
  a registry is consulted.

  Test support only: nothing in `lib/` may depend on it.
  """

  @type mfa_key :: {module(), atom(), arity()}
  @type graph :: %{
          audiences: %{module() => {:guest | :host, [{atom(), arity()}]}},
          calls: %{mfa_key() => MapSet.t(mfa_key())},
          domains: %{mfa_key() => MapSet.t(String.t())},
          dynamic: MapSet.t(mfa_key()),
          modules: MapSet.t(module())
        }
  @type reached :: %{mfa_key() => mfa_key() | :root}

  # `Gettext` functions taking a domain, as {name, arity}; the domain is always
  # the second argument, after the backend.
  @domain_functions MapSet.new([
                      {:dgettext, 3},
                      {:dgettext, 4},
                      {:dngettext, 5},
                      {:dngettext, 6},
                      {:dpgettext, 4},
                      {:dpgettext, 5},
                      {:dpngettext, 6},
                      {:dpngettext, 7}
                    ])

  # `Gettext` functions that always look up the "default" domain.
  @default_domain_functions MapSet.new([
                              {:gettext, 2},
                              {:gettext, 3},
                              {:pgettext, 3},
                              {:pgettext, 4},
                              {:ngettext, 4},
                              {:ngettext, 5},
                              {:pngettext, 6}
                            ])

  @nothing_found %{
    calls: MapSet.new(),
    domains: MapSet.new(),
    dynamic?: false,
    modules: MapSet.new(),
    mfas: MapSet.new()
  }

  @callbacks %{
    Phoenix.LiveComponent => [
      mount: 1,
      update: 2,
      update_many: 1,
      render: 1,
      handle_event: 3,
      handle_async: 3
    ],
    Phoenix.LiveView => [
      mount: 3,
      handle_params: 3,
      handle_event: 3,
      handle_info: 2,
      handle_async: 3,
      render: 1
    ]
  }

  # Behaviours of the app's own whose implementations are handed over as
  # module literals and called back through the behaviour. Their callbacks are
  # read from each behaviour's `@callback` declarations. Besides the booking
  # journey's own: the field validators a form picks by field type, the
  # booking submitter the booking form picks, and the demo provider
  # `Tymeslot.Demo` reads from config with `Tymeslot.Demo.NoOp` as default.
  @literal_behaviours [
    Tymeslot.Bookings.Submitter,
    Tymeslot.Demo.Behaviour,
    Tymeslot.Integrations.Calendar.CalendarBehaviour,
    Tymeslot.Security.FieldValidators.DefinitionValidator,
    Tymeslot.Security.FieldValidators.FieldValidator,
    TymeslotWeb.Themes.Shared.Journey.Fact,
    TymeslotWeb.Themes.Shared.Journey.Navigator,
    TymeslotWeb.Themes.Shared.Voice
  ]

  # Functions only the compiler calls. Phoenix's component verifier holds a
  # `{Mod, :fun}` tuple for every component call in the module, which would read
  # as a dispatch table and re-add calls made only from `host_functions`.
  @compile_time_only [:__phoenix_component_verify__]

  @fixtures_prefix "Elixir.Tymeslot.GettextAudience.Fixtures."

  @doc """
  The `:tymeslot` application's modules, without this graph's own test
  fixtures.
  """
  @spec app_modules() :: [module()]
  def app_modules do
    :tymeslot
    |> Application.spec(:modules)
    |> Enum.reject(&String.starts_with?(Atom.to_string(&1), @fixtures_prefix))
  end

  @doc """
  Builds the graph of `modules`. Every function defined in them is a key of
  `calls`; `domains` holds only functions naming at least one domain;
  `audiences` holds each module declaring an audience, with its host
  functions. Modules are read from their beams and never loaded.

  `:literal_behaviours` names the behaviours, among `modules`, whose
  implementations' module literals stand for their callbacks; it defaults to
  the behaviours the module documentation lists.

  Raises `ArgumentError` naming any module whose beam carries no debug info.
  """
  @spec build([module()], literal_behaviours: [module()]) :: graph()
  def build(modules, opts \\ []) do
    module_set = MapSet.new(modules)
    literal_behaviours = Keyword.get(opts, :literal_behaviours, @literal_behaviours)

    # Reading and converting the debug info is nearly all of the cost, so
    # modules are read in parallel. Module literals and dispatch tuples are
    # resolved afterwards, once every module's behaviours and exports are known.
    read =
      modules
      |> Task.async_stream(&read_module(&1, module_set), ordered: false, timeout: :infinity)
      |> Enum.map(fn
        {:ok, {:ok, module_info}} -> module_info
        {:ok, {:no_debug_info, module}} -> raise ArgumentError, no_debug_info(module)
      end)

    callbacks =
      for %{module: module, callbacks: callbacks} <- read,
          module in literal_behaviours,
          into: @callbacks,
          do: {module, callbacks}

    targets = Map.new(read, &{&1.module, dispatch_targets(&1, callbacks)})

    audiences =
      for %{audience: {_audience, _host_functions} = audience} = info <- read,
          into: %{},
          do: {info.module, audience}

    acc = %{
      audiences: audiences,
      calls: %{},
      domains: %{},
      dynamic: MapSet.new(),
      modules: module_set
    }

    Enum.reduce(read, acc, fn module_info, acc ->
      Enum.reduce(module_info.functions, acc, &add_function(&1, targets, &2))
    end)
  end

  @doc """
  Breadth-first reach from `roots`, never entering a node for which `barrier?`
  returns true. Returns each reached node's parent, `:root` for the roots.
  """
  @spec reach(graph(), [mfa_key()], (mfa_key() -> boolean())) :: reached()
  def reach(graph, roots, barrier?) do
    {reached, queue} =
      Enum.reduce(roots, {%{}, :queue.new()}, fn root, {reached, queue} ->
        if Map.has_key?(reached, root) or barrier?.(root),
          do: {reached, queue},
          else: {Map.put(reached, root, :root), :queue.in(root, queue)}
      end)

    walk(graph, queue, reached, barrier?)
  end

  @doc """
  The chain from a root to `target` in `reached`, root first. Raises
  `KeyError` when `target` was not reached.
  """
  @spec path(reached(), mfa_key()) :: [mfa_key()]
  def path(reached, target), do: path(reached, target, [])

  defp path(reached, node, acc) do
    case Map.fetch!(reached, node) do
      :root -> [node | acc]
      parent -> path(reached, parent, [node | acc])
    end
  end

  defp walk(graph, queue, reached, barrier?) do
    case :queue.out(queue) do
      {:empty, _queue} ->
        reached

      {{:value, node}, queue} ->
        {reached, queue} =
          graph.calls
          |> Map.get(node, MapSet.new())
          |> Enum.reduce({reached, queue}, fn next, {reached, queue} ->
            if Map.has_key?(reached, next) or barrier?.(next),
              do: {reached, queue},
              else: {Map.put(reached, next, node), :queue.in(next, queue)}
          end)

        walk(graph, queue, reached, barrier?)
    end
  end

  defp read_module(module, module_set) do
    with {^module, binary, _file} <- :code.get_object_code(module),
         {:ok, {^module, chunks}} <-
           :beam_lib.chunks(binary, [:debug_info, :attributes, :exports], [:allow_missing_chunks]),
         {:debug_info_v1, backend, data} <- chunks[:debug_info],
         {:ok, forms} <- backend.debug_info(:erlang_v1, module, data, []) do
      functions =
        for {:function, _anno, name, arity, clauses} <- forms,
            name not in @compile_time_only do
          {{module, public_name(name), arity}, scan(clauses, module, module_set, @nothing_found)}
        end

      {:ok,
       %{
         module: module,
         audience: audience(chunks[:attributes]),
         behaviours: chunks[:attributes] |> Keyword.get_values(:behaviour) |> List.flatten(),
         callbacks:
           for({:attribute, _anno, :callback, {callback, _specs}} <- forms, do: callback),
         exports: chunks[:exports],
         functions: functions
       }}
    else
      _missing -> {:no_debug_info, module}
    end
  end

  # The persisted attributes `use TymeslotWeb.Gettext.Audience` sets.
  defp audience(attributes) do
    case Keyword.get(attributes, :gettext_audience) do
      [audience] -> {audience, Keyword.get(attributes, :gettext_host_functions, [])}
      nil -> nil
    end
  end

  defp no_debug_info(module), do: "#{inspect(module)} has no beam with debug info to read"

  # What a literal naming the module stands for: the callbacks it exports of
  # the behaviours in `callbacks` it implements, and its exports by name for
  # dispatch tuples.
  defp dispatch_targets(%{module: module, behaviours: behaviours, exports: exports}, callbacks) do
    callbacks =
      for behaviour <- behaviours,
          callback <- Map.get(callbacks, behaviour, []),
          callback in exports,
          do: {module, elem(callback, 0), elem(callback, 1)}

    %{
      callbacks: callbacks,
      by_name: Enum.group_by(exports, &elem(&1, 0), &{module, elem(&1, 0), elem(&1, 1)})
    }
  end

  defp add_function({key, found}, targets, acc) do
    calls =
      found.modules
      |> Enum.flat_map(&targets[&1].callbacks)
      |> Enum.concat(
        Enum.flat_map(found.mfas, fn {m, f} -> Map.get(targets[m].by_name, f, []) end)
      )
      |> MapSet.new()
      |> MapSet.union(found.calls)
      |> MapSet.delete(key)

    %{
      acc
      | calls: Map.update(acc.calls, key, calls, &MapSet.union(&1, calls)),
        domains: merge_non_empty(acc.domains, key, found.domains),
        dynamic: if(found.dynamic?, do: MapSet.put(acc.dynamic, key), else: acc.dynamic)
    }
  end

  defp merge_non_empty(map, key, set) do
    if MapSet.size(set) == 0,
      do: map,
      else: Map.update(map, key, set, &MapSet.union(&1, set))
  end

  # `defoverridable` keeps the overridden body as `:"name (overridable N)"`,
  # reached only through `name` itself (Phoenix makes every function component
  # with `attr` overridable). Folding it into `name` keeps its domains on the
  # function a module author names, in error messages and in `host_functions`.
  defp public_name(name) do
    case String.split(Atom.to_string(name), " (overridable ", parts: 2) do
      [public, _counter] -> String.to_existing_atom(public)
      [_unchanged] -> name
    end
  end

  defp scan(
         {:call, _call_anno,
          {:remote, _remote_anno, {:atom, _module_anno, Gettext}, {:atom, _fun_anno, fun}}, args},
         module,
         module_set,
         found
       ) do
    scan(args, module, module_set, record_gettext(fun, args, found))
  end

  defp scan(
         {:call, _call_anno,
          {:remote, _remote_anno, {:atom, _module_anno, callee}, {:atom, _fun_anno, fun}}, args},
         module,
         module_set,
         found
       ) do
    scan(args, module, module_set, add_call(found, module_set, {callee, fun, length(args)}))
  end

  defp scan({:call, _call_anno, {:atom, _fun_anno, fun}, args}, module, module_set, found) do
    scan(
      args,
      module,
      module_set,
      add_call(found, module_set, {module, public_name(fun), length(args)})
    )
  end

  defp scan(
         {:fun, _capture_anno,
          {:function, {:atom, _module_anno, callee}, {:atom, _fun_anno, fun},
           {:integer, _arity_anno, arity}}},
         _module,
         module_set,
         found
       ) do
    add_call(found, module_set, {callee, fun, arity})
  end

  defp scan({:fun, _capture_anno, {:function, fun, arity}}, module, module_set, found)
       when is_atom(fun) do
    add_call(found, module_set, {module, public_name(fun), arity})
  end

  defp scan(
         {:tuple, _tuple_anno, [{:atom, _module_anno, target}, {:atom, _fun_anno, fun} | rest]} =
           tuple,
         module,
         module_set,
         found
       )
       when length(rest) <= 1 do
    found =
      if MapSet.member?(module_set, target),
        do: %{found | mfas: MapSet.put(found.mfas, {target, fun})},
        else: found

    scan(Tuple.to_list(tuple), module, module_set, found)
  end

  defp scan({:atom, _anno, atom}, _module, module_set, found) do
    if MapSet.member?(module_set, atom),
      do: %{found | modules: MapSet.put(found.modules, atom)},
      else: found
  end

  defp scan(tuple, module, module_set, found) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> scan(module, module_set, found)
  end

  defp scan(list, module, module_set, found) when is_list(list) do
    Enum.reduce(list, found, &scan(&1, module, module_set, &2))
  end

  defp scan(_leaf, _module, _module_set, found), do: found

  defp add_call(found, module_set, {callee, _fun, _arity} = key) do
    if MapSet.member?(module_set, callee),
      do: %{found | calls: MapSet.put(found.calls, key)},
      else: found
  end

  defp record_gettext(fun, args, found) do
    cond do
      MapSet.member?(@domain_functions, {fun, length(args)}) ->
        record_domain(Enum.at(args, 1), found)

      MapSet.member?(@default_domain_functions, {fun, length(args)}) ->
        add_domain(found, "default")

      true ->
        found
    end
  end

  defp record_domain(
         {:bin, _bin_anno,
          [{:bin_element, _element_anno, {:string, _string_anno, chars}, :default, :default}]},
         found
       ) do
    add_domain(found, List.to_string(chars))
  end

  defp record_domain({:atom, _anno, :default}, found), do: add_domain(found, "default")
  defp record_domain(_non_literal, found), do: %{found | dynamic?: true}

  defp add_domain(found, domain), do: %{found | domains: MapSet.put(found.domains, domain)}
end
