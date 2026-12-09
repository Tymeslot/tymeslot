defmodule Tymeslot.GettextCheck.CallSitesTest do
  use ExUnit.Case, async: true

  @moduletag :dev_support
  @moduletag :i18n

  alias Tymeslot.GettextCheck.CallSites

  @module """
  defmodule Page do
    @moduledoc "Renders the page with dgettext/2."
    use Gettext, backend: App.Gettext

    @domain "booking"

    def title(count) do
      if count > 0, do: dgettext(@domain, "Book"), else: :none
    end

    def note, do: dgettext("booking", "Save (draft)")
  end
  """

  defp unchanged?(path, before, edited),
    do: CallSites.digest(path, before) == CallSites.digest(path, edited)

  defp edit(source, from, to) do
    assert source =~ from, "the edit must apply to the source"
    String.replace(source, from, to)
  end

  describe "an Elixir source" do
    test "ignores logic around a call" do
      assert unchanged?("page.ex", @module, edit(@module, "count > 0", "count > 1"))
    end

    test "ignores reformatting and lines inserted above a call" do
      edited =
        @module
        |> edit(
          ~s|dgettext("booking", "Save (draft)")|,
          ~s|dgettext(\n  "booking",\n  "Save (draft)"\n)|
        )
        |> edit("  def note", "  def other, do: :ok\n\n  def note")

      assert unchanged?("page.ex", @module, edited)
    end

    test "ignores documentation that mentions gettext" do
      assert unchanged?("page.ex", @module, edit(@module, "with dgettext/2", "with gettext"))
    end

    test "moves when a message changes" do
      refute unchanged?("page.ex", @module, edit(@module, "Save (draft)", "Save draft"))
    end

    test "moves when a message's domain changes" do
      refute unchanged?(
               "page.ex",
               @module,
               edit(@module, ~s|dgettext("booking"|, ~s|dgettext("emails"|)
             )
    end

    test "moves when an attribute a call reads changes" do
      refute unchanged?(
               "page.ex",
               @module,
               edit(@module, ~s|@domain "booking"|, ~s|@domain "emails"|)
             )
    end

    test "moves when an attribute read through another attribute changes" do
      source = ~s|@base "booking"\n@domain @base\ndef a, do: dgettext(@domain, "Book")\n|

      refute unchanged?("page.ex", source, edit(source, ~s|@base "booking"|, ~s|@base "emails"|))
    end

    test "moves when the backend changes" do
      refute unchanged?("page.ex", @module, edit(@module, "App.Gettext", "Other.Gettext"))
    end

    test "moves when an extracted comment changes" do
      source = ~s|def a do\n  gettext_comment("Shown on the button")\n  gettext("Go")\nend\n|

      refute unchanged?("a.ex", source, edit(source, "on the button", "in the menu"))
    end

    test "moves when a call is added" do
      refute unchanged?(
               "page.ex",
               @module,
               edit(@module, "else: :none", ~s|else: dgettext("booking", "None")|)
             )
    end

    test "ignores a call's bindings and count, which are read only at runtime" do
      source =
        ~s|def a(n, user) do\n  dngettext("booking", "One slot", "%{count} slots", n, url: url(user))\nend\n|

      assert unchanged?("a.ex", source, edit(source, "url: url(user)", "url: link(user)"))
      assert unchanged?("a.ex", source, edit(source, ", n,", ", length(user),"))
      refute unchanged?("a.ex", source, edit(source, "%{count} slots", "%{count} times"))
    end

    test "counts a gettext call nested in another call's bindings" do
      source =
        ~s|def a, do: dgettext("booking", "Book %{what}", what: dgettext("booking", "a slot"))\n|

      refute unchanged?("a.ex", source, edit(source, "a slot", "a time"))
    end

    test "reads the calls inside a ~H template, not its markup" do
      source =
        ~s|def render(assigns) do\n  ~H"""\n  <p class="a">{dgettext("booking", "Hi %{n}", n: @name)}</p>\n  """\nend\n|

      assert unchanged?("live.ex", source, edit(source, ~s|class="a"|, ~s|class="b"|))
      refute unchanged?("live.ex", source, edit(source, "Hi %{n}", "Hello %{n}"))
    end
  end

  describe "a template" do
    @template ~s|<div class="a">\n  <.button label={dgettext("booking", "Save (draft)")} />\n</div>\n|

    test "ignores markup around a call" do
      assert unchanged?(
               "page.html.heex",
               @template,
               edit(@template, ~s|class="a"|, ~s|class="b"|)
             )
    end

    test "moves when a message changes" do
      refute unchanged?("page.html.heex", @template, edit(@template, "Save (draft)", "Save"))
    end

    test "ignores a call's bindings but counts a call nested in them" do
      source =
        ~s|<p>{dgettext("booking", "Hi %{n}", n: @name, by: dgettext("booking", "you"))}</p>\n|

      assert unchanged?("page.html.heex", source, edit(source, "n: @name", "n: @user.name"))
      refute unchanged?("page.html.heex", source, edit(source, ~s|"you"|, ~s|"them"|))
    end
  end

  describe "a file it cannot narrow is digested whole" do
    test "a template mentioning gettext outside a call" do
      source = ~s|<p>Messages come from gettext.</p>\n<p class="a">{gettext("Hi")}</p>\n|

      refute unchanged?("page.html.heex", source, edit(source, ~s|class="a"|, ~s|class="b"|))
    end

    test "a file defining a macro" do
      source = ~s|defmacro t(msgid) do\n  x = 1\n  quote do: gettext(unquote(msgid))\nend\n|

      refute unchanged?("macro.ex", source, edit(source, "x = 1", "x = 2"))
    end

    test "a call whose message is filled in by unquote" do
      source = """
      @days [{1, "Monday"}]

      for {number, name} <- @days do
        defp day(unquote(number)), do: dgettext("series", unquote("on \#{name}"))
      end
      """

      refute unchanged?("rule.ex", source, edit(source, ~s|"Monday"|, ~s|"Tuesday"|))
    end

    test "a call piped into, in a source and in a template" do
      source = ~s|def a, do: "Hi" \|> gettext()\n|
      template = ~s|<p>{"Hi" \|> gettext()}</p>\n|

      refute unchanged?("page.ex", source, edit(source, ~s|"Hi"|, ~s|"Hello"|))
      refute unchanged?("page.html.heex", template, edit(template, ~s|"Hi"|, ~s|"Hello"|))
    end

    test "a file that does not parse" do
      source = ~s|def a, do: gettext("Hi")\nend end\n|

      refute unchanged?("broken.ex", source, edit(source, "end end", "end end end"))
    end
  end
end
