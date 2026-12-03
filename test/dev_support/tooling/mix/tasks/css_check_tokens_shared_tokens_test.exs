defmodule Mix.Tasks.Css.CheckTokens.SharedTokensTest do
  use Tymeslot.Test.CssTokensCase, async: true

  @moduletag :dev_support

  test "rejects a token defined twice in a theme's variables.css",
       %{root: root, modules: modules} do
    File.write!(
      Path.join(modules, "variables.css"),
      variables_css() <> ":root {\n  --ink-1: 1;\n}\n"
    )

    assert {output, 1} = run_script(root)
    assert output =~ "Found duplicate token definitions"
    assert output =~ "--ink-1"
  end

  test "rejects a token read in shared/ that no theme is required to define", %{root: root} do
    File.write!(
      Path.join(root, "shared/components/notice.css"),
      ".notice {\n  color: var(--notice-undeclared-ink);\n}\n"
    )

    assert {output, 1} = run_script(root)
    assert output =~ "REQUIRED_TOKENS does not list"
    assert output =~ "--notice-undeclared-ink"
  end

  test "accepts a token read in shared/ that a shared file defines", %{root: root} do
    File.write!(
      Path.join(root, "shared/components/notice.css"),
      ":root {\n  --notice-local-gap: var(--space-sm);\n}\n.notice {\n  gap: var(--notice-local-gap);\n}\n"
    )

    assert {_output, 0} = run_script(root)
  end

  test "accepts a token read in shared/ that a shared :where(:root) block defaults", %{
    root: root
  } do
    File.write!(
      Path.join(root, "shared/tokens.css"),
      ":where(:root) {\n  --notice-default-gap: var(--space-sm);\n}\n"
    )

    File.write!(
      Path.join(root, "shared/components/notice.css"),
      ".notice {\n  gap: var(--notice-default-gap);\n}\n"
    )

    assert {_output, 0} = run_script(root)
  end

  test "accepts a token read in shared/ with a fallback", %{root: root} do
    File.write!(
      Path.join(root, "shared/components/notice.css"),
      ".notice {\n  border-color: var(--color-gray-200, currentColor);\n}\n"
    )

    assert {_output, 0} = run_script(root)
  end

  test "rejects a theme that leaves out a scale token the shared styles read",
       %{root: root, modules: modules} do
    File.write!(
      Path.join(modules, "variables.css"),
      String.replace(variables_css(), "  --icon-sm: 0;\n", "")
    )

    assert {output, 1} = run_script(root)
    assert output =~ "Missing token: --icon-sm"
  end
end
