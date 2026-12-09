defmodule TymeslotWeb.Gettext.AudienceGraphTest do
  # Not async: compiling fixtures adds a code path and defines modules, both
  # global to the VM.
  use ExUnit.Case, async: false

  @moduletag :i18n
  @moduletag :unit
  @moduletag sync: [:file_system, :global_state]

  alias Tymeslot.GettextAudience.Fixtures.Comp
  alias Tymeslot.GettextAudience.Fixtures.Components
  alias Tymeslot.GettextAudience.Fixtures.Defaults
  alias Tymeslot.GettextAudience.Fixtures.Dynamic
  alias Tymeslot.GettextAudience.Fixtures.Guest
  alias Tymeslot.GettextAudience.Fixtures.GuestLive
  alias Tymeslot.GettextAudience.Fixtures.Helper
  alias Tymeslot.GettextAudience.Fixtures.HostOnly
  alias Tymeslot.GettextAudience.Fixtures.Plurals
  alias Tymeslot.GettextAudience.Fixtures.Themed
  alias Tymeslot.GettextAudience.Graph
  alias TymeslotWeb.Gettext.Audience

  @fixtures [
    Guest,
    Helper,
    Components,
    HostOnly,
    Dynamic,
    Themed,
    Comp,
    Plurals,
    Defaults,
    GuestLive
  ]

  # A behaviour whose implementation a function hands over as a module literal.
  @step_source """
  defmodule Tymeslot.GettextAudience.Fixtures.Step do
    @compile {:debug_info, true}
    @callback handle(term()) :: term()
  end

  defmodule Tymeslot.GettextAudience.Fixtures.StepImpl do
    @compile {:debug_info, true}
    @behaviour Tymeslot.GettextAudience.Fixtures.Step

    @impl Tymeslot.GettextAudience.Fixtures.Step
    def handle(term), do: term

    def helper, do: :ok
  end

  defmodule Tymeslot.GettextAudience.Fixtures.Journey do
    @compile {:debug_info, true}
    def steps, do: [Tymeslot.GettextAudience.Fixtures.StepImpl]
  end
  """

  setup_all do
    %{graph: Graph.build(@fixtures)}
  end

  defp host_barrier({module, _fun, _arity}), do: Audience.audience(module) == :host

  # Compiles `source` to beams on disk (`Code.compile_string/1` writes none,
  # so a module compiled that way has no object code to read either way) and
  # returns its modules sorted. `mix test` turns the `:debug_info` compiler
  # option off for code compiled while tests run, so a module that needs debug
  # info says so with `@compile`.
  defp compile_to_tmp_path(source) do
    dir = Path.join(System.tmp_dir!(), "gettext-audience-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    file = Path.join(dir, "fixture.ex")
    File.write!(file, source)

    {:ok, modules, _diagnostics} =
      Kernel.ParallelCompiler.compile_to_path([file], dir, return_diagnostics: true)

    Code.prepend_path(dir)

    on_exit(fn ->
      Code.delete_path(dir)

      for module <- modules do
        :code.delete(module)
        :code.purge(module)
      end

      File.rm_rf!(dir)
    end)

    Enum.sort(modules)
  end

  defp reach_from_guest(graph), do: Graph.reach(graph, [{Guest, :render, 1}], &host_barrier/1)

  describe "build/2" do
    test "records literal domains per function", %{graph: graph} do
      assert MapSet.member?(graph.domains[{Components, :chip, 1}], "booking")
      assert MapSet.member?(graph.domains[{Helper, :label, 0}], "dashboard_common")
      assert graph.domains[{Themed, :story, 0}] == MapSet.new(["dashboard_appearance"])
    end

    test "records the domain of plural and context calls", %{graph: graph} do
      assert graph.domains[{Plurals, :votes, 1}] == MapSet.new(["booking_polls"])
      assert graph.domains[{Plurals, :seats, 1}] == MapSet.new(["booking_sessions"])
    end

    test "records each declared audience with its host functions", %{graph: graph} do
      assert graph.audiences[Guest] == {:guest, []}
      assert graph.audiences[Themed] == {:guest, [story: 0]}
      assert graph.audiences[HostOnly] == {:host, []}
      refute Map.has_key?(graph.audiences, Helper)
    end

    test "records calls without a domain as the default domain", %{graph: graph} do
      assert graph.domains[{Defaults, :function_call, 0}] == MapSet.new(["default"])
      assert graph.domains[{Defaults, :bare_macro, 0}] == MapSet.new(["default"])
      refute MapSet.member?(graph.dynamic, {Defaults, :bare_macro, 0})
    end

    test "folds an overridable function component into its public name", %{graph: graph} do
      assert graph.domains[{Components, :local_comp, 1}] == MapSet.new(["booking_errors"])

      overridable =
        for {_module, fun, _arity} <- Map.keys(graph.calls),
            Atom.to_string(fun) =~ "overridable",
            do: fun

      assert overridable == []
    end

    test "follows calls inside closures", %{graph: graph} do
      assert MapSet.member?(graph.calls[{Guest, :labels, 1}], {Helper, :label, 0})
    end

    test "follows function-component captures", %{graph: graph} do
      assert Map.has_key?(reach_from_guest(graph), {Components, :chip, 1})
    end

    test "follows local function-component captures", %{graph: graph} do
      assert {Components, :local_comp, 1} in graph.calls[{Components, :chip, 1}]
    end

    test "follows live_component module references", %{graph: graph} do
      assert Map.has_key?(reach_from_guest(graph), {Comp, :render, 1})
    end

    test "follows a LiveView module literal to its exported callbacks", %{graph: graph} do
      nested = for {GuestLive, _fun, _arity} = key <- graph.calls[{Guest, :nested, 1}], do: key

      assert Enum.sort(nested) == [{GuestLive, :mount, 3}, {GuestLive, :render, 1}]
    end

    test "follows a literal_behaviours implementation to its callbacks alone" do
      [journey, step, step_impl] = compile_to_tmp_path(@step_source)

      modules = [journey, step, step_impl]
      expanded = Graph.build(modules, literal_behaviours: [step])

      assert expanded.calls[{journey, :steps, 0}] == MapSet.new([{step_impl, :handle, 1}])
      assert Graph.build(modules).calls[{journey, :steps, 0}] == MapSet.new()
    end

    test "follows dispatch tuples to every exported arity", %{graph: graph} do
      handlers = graph.calls[{Guest, :handlers, 0}]

      assert {Helper, :label, 0} in handlers
      assert {Plurals, :votes, 1} in handlers
    end

    test "leaves out functions only the compiler calls", %{graph: graph} do
      assert Map.has_key?(graph.calls, {Guest, :render, 1})
      refute Map.has_key?(graph.calls, {Guest, :__phoenix_component_verify__, 1})
    end

    test "flags a non-literal domain as dynamic", %{graph: graph} do
      assert MapSet.member?(graph.dynamic, {Dynamic, :f, 1})
      refute MapSet.member?(graph.dynamic, {Helper, :label, 0})
    end

    test "does not record calls to modules outside the set", %{graph: graph} do
      assert graph.calls[{Dynamic, :f, 1}] == MapSet.new()
    end

    test "names a module compiled without debug info" do
      [without_debug_info, with_debug_info] =
        compile_to_tmp_path("""
        defmodule Tymeslot.GettextAudience.Fixtures.WithDebugInfo do
          @compile {:debug_info, true}
          def f, do: :ok
        end

        defmodule Tymeslot.GettextAudience.Fixtures.NoDebugInfo do
          @compile {:debug_info, false}
          def f, do: :ok
        end
        """)

      assert Map.has_key?(Graph.build([with_debug_info]).calls, {with_debug_info, :f, 0})
      assert_raise ArgumentError, ~r/NoDebugInfo/, fn -> Graph.build([without_debug_info]) end
    end
  end

  describe "app_modules/0" do
    test "lists the application's modules without the fixtures" do
      modules = Graph.app_modules()

      assert Graph in modules
      refute Guest in modules
    end
  end

  describe "reach/3" do
    test "stops at a :host barrier", %{graph: graph} do
      reached = reach_from_guest(graph)

      assert {HostOnly, :banner, 0} in graph.calls[{Guest, :render, 1}]
      assert Map.has_key?(reached, {Helper, :label, 0})
      refute Enum.any?(Map.keys(reached), fn {module, _fun, _arity} -> module == HostOnly end)
    end

    test "path/2 names the chain", %{graph: graph} do
      assert Graph.path(reach_from_guest(graph), {Helper, :label, 0}) ==
               [{Guest, :render, 1}, {Helper, :label, 0}]
    end
  end

  describe "guest_reach/2" do
    test "starts from every function of a :guest module", %{graph: graph} do
      roots = Graph.guest_roots(graph)

      assert {Guest, :render, 1} in roots
      assert {Themed, :story, 0} in roots
      refute Enum.any?(roots, fn {module, _fun, _arity} -> module in [Helper, HostOnly] end)
    end

    test "stops at a :host module and at a host_functions entry", %{graph: graph} do
      reached = Graph.guest_reach(graph, Graph.guest_roots(graph))

      assert Map.has_key?(reached, {Helper, :label, 0})
      assert Map.has_key?(reached, {Themed, :caption, 0})
      refute Map.has_key?(reached, {Themed, :story, 0})
      refute Enum.any?(Map.keys(reached), fn {module, _fun, _arity} -> module == HostOnly end)
    end
  end

  describe "violations/3" do
    test "reports a host domain a guest root reaches, with its path", %{graph: graph} do
      assert Graph.violations(graph, [{Guest, :render, 1}], Audience.guest_domains()) == [
               {"dashboard_common", {Helper, :label, 0},
                [{Guest, :render, 1}, {Helper, :label, 0}]}
             ]
    end

    test "exempts a host_functions entry but not its sibling", %{graph: graph} do
      offending =
        for {domain, mfa, _path} <-
              Graph.violations(graph, Graph.guest_roots(graph), Audience.guest_domains()),
            do: {domain, mfa}

      assert offending == [
               {"dashboard_appearance", {Themed, :caption, 0}},
               {"dashboard_common", {Helper, :label, 0}}
             ]
    end
  end

  describe "unclassified_literals/2" do
    test "names a literal of an app behaviour on neither list, with its path" do
      [journey, step, step_impl] = compile_to_tmp_path(@step_source)
      modules = [journey, step, step_impl]
      roots = [{journey, :steps, 0}]

      unlisted = Graph.build(modules, literal_behaviours: [], unfollowed_behaviours: [])

      assert Graph.unclassified_literals(unlisted, Graph.guest_reach(unlisted, roots)) == [
               {step, step_impl, {journey, :steps, 0}, [{journey, :steps, 0}]}
             ]

      for opts <- [[literal_behaviours: [step]], [unfollowed_behaviours: [step]]] do
        listed = Graph.build(modules, opts)

        assert Graph.unclassified_literals(listed, Graph.guest_reach(listed, roots)) == [],
               inspect(opts)
      end
    end

    test "ignores literals no reached function holds" do
      [journey, step, step_impl] = compile_to_tmp_path(@step_source)
      graph = Graph.build([journey, step, step_impl], literal_behaviours: [])

      assert Graph.unclassified_literals(
               graph,
               Graph.guest_reach(graph, [{step_impl, :handle, 1}])
             ) ==
               []
    end
  end

  describe "Audience" do
    test "reads the declared audience" do
      assert Audience.audience(Guest) == :guest
      assert Audience.audience(HostOnly) == :host
      assert Audience.audience(Helper) == nil
    end

    test "host_functions are readable" do
      assert Audience.host_functions(Themed) == [story: 0]
      assert Audience.host_functions(Guest) == []
      assert Audience.host_functions(Helper) == []
    end

    test "host_functions on a :host module fails to compile" do
      on_exit(fn ->
        for module <- [
              Tymeslot.GettextAudience.Fixtures.PlainHost,
              Tymeslot.GettextAudience.Fixtures.BadHost
            ] do
          :code.delete(module)
          :code.purge(module)
        end
      end)

      [{plain_host, _binary}] =
        Code.compile_string("""
        defmodule Tymeslot.GettextAudience.Fixtures.PlainHost do
          use TymeslotWeb.Gettext.Audience, [:host]
        end
        """)

      assert Audience.audience(plain_host) == :host

      assert_raise ArgumentError, ~r/host_functions/, fn ->
        Code.compile_string("""
        defmodule Tymeslot.GettextAudience.Fixtures.BadHost do
          use TymeslotWeb.Gettext.Audience, [:host, host_functions: [story: 0]]
        end
        """)
      end
    end

    test "guest_domains/0 is sorted and names only existing catalogues" do
      domains = Audience.guest_domains()

      assert domains == Enum.sort(domains)
      assert "booking" in domains
      refute "dashboard_common" in domains

      missing =
        Enum.reject(
          domains,
          &File.exists?(Path.join(Application.app_dir(:tymeslot, "priv/gettext"), &1 <> ".pot"))
        )

      assert missing == []
    end
  end
end
