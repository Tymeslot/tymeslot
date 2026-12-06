defmodule Mix.Tasks.Css.CheckTokens.ColourTest do
  use Tymeslot.Test.CssTokensCase, async: true

  @moduletag :dev_support

  test "passes when colour literals live only in token files", %{root: root} do
    File.write!(
      Path.join(root, "shared/tokens.css"),
      ":root {\n  --tint: rgba(0, 0, 0, 0.5);\n}\n"
    )

    assert {_output, 0} = run_script(root)
  end

  test "rejects an rgba() literal in a theme module", %{root: root, modules: modules} do
    File.write!(
      Path.join(modules, "card.css"),
      ".card {\n  background: rgba(255, 255, 255, 0.1);\n}\n"
    )

    assert {output, 1} = run_script(root)
    assert output =~ "themes/demo/modules/card.css:2:"
  end

  test "rejects a hex literal in a shared component", %{root: root} do
    File.write!(
      Path.join(root, "shared/components/notice.css"),
      ".notice {\n  color: #fbbf24;\n}\n"
    )

    assert {output, 1} = run_script(root)
    assert output =~ "shared/components/notice.css:2:"
  end

  test "ignores literals inside comments", %{root: root, modules: modules} do
    File.write!(
      Path.join(modules, "card.css"),
      ".card {\n  /* was rgba(0, 0, 0, 0.5) */\n  color: var(--ink-1);\n}\n"
    )

    assert {_output, 0} = run_script(root)
  end

  test "does not read an ID in a multi-line selector list as a hex colour",
       %{root: root, modules: modules} do
    File.write!(
      Path.join(modules, "card.css"),
      "#add-guest,\n#fade,\n.card #bad > .x {\n  color: var(--ink-1);\n}\n" <>
        "@media (min-width: 40rem) {\n  #cafe,\n  #beef {\n    color: var(--ink-2);\n  }\n}\n"
    )

    assert {_output, 0} = run_script(root)
  end

  test "rejects a hex literal in a declaration after a multi-line selector list",
       %{root: root, modules: modules} do
    File.write!(
      Path.join(modules, "card.css"),
      "#add-guest,\n#fade {\n  color: #fade;\n}\n"
    )

    assert {output, 1} = run_script(root)
    assert output =~ "themes/demo/modules/card.css:3:"
    refute output =~ "themes/demo/modules/card.css:1:"
  end
end
