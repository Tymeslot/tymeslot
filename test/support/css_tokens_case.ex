defmodule Tymeslot.Test.CssTokensCase do
  @moduledoc """
  Shared ExUnit case template for the tests of `scripts/test_css_tokens.sh`
  (`Mix.Tasks.Css.CheckTokens.*`).

  Every test builds a throwaway scheduling-CSS tree that passes the script,
  changes one thing in it, and shells out to the script. Each run costs about a
  second, and ExUnit runs one module's tests serially, so the tests are spread
  over several async modules by topic and this template carries the tree they
  share.

  `setup` yields `%{root: root, modules: modules}`: the tree's root, and its
  `themes/demo/modules` directory. `run_script/1` runs the script against a
  root and returns `{output, exit_status}`.
  """

  use ExUnit.CaseTemplate

  @script "scripts/test_css_tokens.sh"

  using do
    quote do
      # A directory per module and test, so suite partitions running at the
      # same time never share a tree.
      @moduletag :tmp_dir

      import Tymeslot.Test.CssTokensCase,
        only: [run_script: 1, variables_css: 0, theme_css: 0, theme_css: 1]
    end
  end

  setup %{tmp_dir: root} do
    modules = Path.join(root, "themes/demo/modules")
    File.mkdir_p!(modules)
    File.mkdir_p!(Path.join(root, "shared/components"))

    # The real token contract, whose :where(:root) block defaults tokens the
    # shared styles read (the border widths, the role aliases and the rest).
    File.cp!("assets/css/scheduling/shared/tokens.css", Path.join(root, "shared/tokens.css"))

    File.write!(Path.join(root, "themes/demo/theme.css"), theme_css())

    File.write!(Path.join(modules, "variables.css"), variables_css())
    File.write!(Path.join(modules, "card.css"), ".card {\n  color: var(--ink-1);\n}\n")

    %{root: root, modules: modules}
  end

  @doc "Runs the script against the tree at `root`, returning `{output, exit_status}`."
  @spec run_script(Path.t()) :: {String.t(), non_neg_integer()}
  def run_script(root) do
    System.cmd("bash", [@script], env: [{"SCHEDULING_CSS_ROOT", root}], stderr_to_stdout: true)
  end

  @doc "The `variables.css` body the tree's demo theme starts with."
  @spec variables_css() :: String.t()
  def variables_css do
    tokens =
      ~r/^\s+"(--[a-z0-9-]+)"\s*$/m
      |> Regex.scan(File.read!(@script), capture: :all_but_first)
      |> List.flatten()

    ":root {\n" <> Enum.map_join(tokens, "", &"  #{&1}: 0;\n") <> "}\n"
  end

  @doc """
  The demo theme's `theme.css`: every shared file the script requires a theme to
  import, read from the script itself, then the theme's own modules. `skip`
  leaves one shared file out.
  """
  @spec theme_css(String.t() | nil) :: String.t()
  def theme_css(skip \\ nil) do
    shared =
      ~r/^\s+"(shared\/[a-z\/-]+\.css)"\s*$/m
      |> Regex.scan(File.read!(@script), capture: :all_but_first)
      |> List.flatten()
      |> List.delete(skip)

    Enum.map_join(shared, "", &~s(@import "../../#{&1}";\n)) <>
      ~s(@import "./modules/variables.css";\n@import "./modules/card.css";\n)
  end
end
