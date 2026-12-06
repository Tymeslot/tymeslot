defmodule Mix.Tasks.Css.CheckTokens.ThemeStructureTest do
  use Tymeslot.Test.CssTokensCase, async: true

  @moduletag :dev_support

  test "rejects a theme without a variables.css", %{root: root, modules: modules} do
    File.rm!(Path.join(modules, "variables.css"))

    File.write!(
      Path.join(root, "themes/demo/theme.css"),
      String.replace(theme_css(), ~s(@import "./modules/variables.css";\n), "")
    )

    assert {output, 1} = run_script(root)
    assert output =~ "No modules/variables.css"
  end

  test "rejects a theme without a theme.css", %{root: root} do
    File.rm!(Path.join(root, "themes/demo/theme.css"))

    assert {output, 1} = run_script(root)
    assert output =~ "No theme.css"
  end

  test "rejects a theme that does not import a shared file every theme needs", %{root: root} do
    File.write!(
      Path.join(root, "themes/demo/theme.css"),
      theme_css("shared/components/polls.css")
    )

    assert {output, 1} = run_script(root)
    assert output =~ "Missing shared import: shared/components/polls.css"
  end

  test "accepts the shared import written with single quotes or a url()", %{root: root} do
    css =
      theme_css()
      |> String.replace(
        ~s(@import "../../shared/embed.css";),
        ~s(@import '../../shared/embed.css';)
      )
      |> String.replace(
        ~s(@import "../../shared/tokens.css";),
        ~s[@import url("../../shared/tokens.css");]
      )

    File.write!(Path.join(root, "themes/demo/theme.css"), css)
    assert {_output, 0} = run_script(root)
  end

  test "does not count a commented-out import", %{root: root} do
    css =
      String.replace(
        theme_css(),
        ~s(@import "../../shared/embed.css";),
        ~s(/* @import "../../shared/embed.css"; */)
      )

    File.write!(Path.join(root, "themes/demo/theme.css"), css)
    assert {output, 1} = run_script(root)
    assert output =~ "Missing shared import: shared/embed.css"
  end
end
