defmodule TymeslotWeb.Components.CoreComponentsButtonsTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :components
  @moduletag :dashboard

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias TymeslotWeb.Components.CoreComponents
  alias TymeslotWeb.Components.CoreComponents.Buttons

  defp render_doc(template, assigns \\ %{}) do
    template |> render_component(assigns) |> LazyHTML.from_fragment()
  end

  defp classes(doc, selector) do
    [class] = doc |> LazyHTML.query(selector) |> LazyHTML.attribute("class")
    String.split(class)
  end

  defp attr_of(doc, selector, name),
    do: doc |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  describe "action_button/1" do
    test "defaults to a primary, medium, type=button button" do
      doc =
        render_doc(fn assigns ->
          ~H"""
          <Buttons.action_button>Save</Buttons.action_button>
          """
        end)

      assert attr_of(doc, "button", "type") == ["button"]
      assert classes(doc, "button") == ["action-button", "action-button--primary"]
      assert doc |> LazyHTML.query("button") |> LazyHTML.text() |> String.trim() == "Save"
      assert Enum.empty?(LazyHTML.query(doc, "button svg"))
    end

    test "maps each size to its modifier, with :md as the unmodified base" do
      for {size, expected} <- [sm: "action-button--sm", lg: "action-button--lg"] do
        doc =
          render_doc(
            fn assigns ->
              ~H"""
              <Buttons.action_button size={@size}>Go</Buttons.action_button>
              """
            end,
            %{size: size}
          )

        assert expected in classes(doc, "button")
      end

      doc =
        render_doc(fn assigns ->
          ~H"""
          <Buttons.action_button size={:md}>Go</Buttons.action_button>
          """
        end)

      refute Enum.any?(
               classes(doc, "button"),
               &(&1 in ["action-button--sm", "action-button--lg"])
             )
    end

    test "maps each variant to its kebab-case modifier" do
      expected = %{
        primary: "action-button--primary",
        secondary: "action-button--secondary",
        danger: "action-button--danger",
        danger_soft: "action-button--danger-soft",
        outline: "action-button--outline",
        ghost: "action-button--ghost",
        success: "action-button--success",
        on_dark: "action-button--on-dark"
      }

      for {variant, class} <- expected do
        doc =
          render_doc(
            fn assigns ->
              ~H"""
              <Buttons.action_button variant={@variant}>Go</Buttons.action_button>
              """
            end,
            %{variant: variant}
          )

        assert class in classes(doc, "button"), "#{variant} should render #{class}"
      end
    end

    test "renders a leading, decorative icon before the label" do
      doc =
        render_doc(fn assigns ->
          ~H"""
          <Buttons.action_button icon="hero-plus" size={:sm}>Add</Buttons.action_button>
          """
        end)

      assert [svg_class] = attr_of(doc, "button > svg:first-child", "class")
      assert svg_class =~ "w-4 h-4"
      assert attr_of(doc, "button > svg", "aria-hidden") == ["true"]
    end

    test "passes type, form, disabled and global attributes through" do
      doc =
        render_doc(fn assigns ->
          ~H"""
          <Buttons.action_button type="submit" form="f" disabled phx-click="go" class="w-full">
            Go
          </Buttons.action_button>
          """
        end)

      assert attr_of(doc, "button", "type") == ["submit"]
      assert attr_of(doc, "button", "form") == ["f"]
      assert attr_of(doc, "button", "disabled") == [""]
      assert attr_of(doc, "button", "phx-click") == ["go"]
      assert "w-full" in classes(doc, "button")
    end
  end

  describe "action_link/1" do
    test "navigate renders a live redirect link with the button look" do
      doc =
        render_doc(fn assigns ->
          ~H"""
          <Buttons.action_link navigate="/dashboard" variant={:secondary} size={:sm}>
            Open
          </Buttons.action_link>
          """
        end)

      assert attr_of(doc, "a", "href") == ["/dashboard"]
      assert attr_of(doc, "a", "data-phx-link") == ["redirect"]

      assert classes(doc, "a") == [
               "action-button",
               "action-button--secondary",
               "action-button--sm"
             ]
    end

    test "patch renders a live patch link" do
      doc =
        render_doc(fn assigns ->
          ~H"""
          <Buttons.action_link patch="/dashboard?tab=a">Tab</Buttons.action_link>
          """
        end)

      assert attr_of(doc, "a", "href") == ["/dashboard?tab=a"]
      assert attr_of(doc, "a", "data-phx-link") == ["patch"]
    end

    test "href renders a plain link carrying target, rel and an icon" do
      doc =
        render_doc(fn assigns ->
          ~H"""
          <Buttons.action_link
            href="https://meet.example.com/x"
            target="_blank"
            rel="noopener noreferrer"
            icon="hero-video-camera-mini"
            variant={:on_dark}
          >
            Join meeting
          </Buttons.action_link>
          """
        end)

      assert attr_of(doc, "a", "href") == ["https://meet.example.com/x"]
      assert attr_of(doc, "a", "target") == ["_blank"]
      assert attr_of(doc, "a", "rel") == ["noopener noreferrer"]
      assert attr_of(doc, "a", "data-phx-link") == []
      assert "action-button--on-dark" in classes(doc, "a")
      assert Enum.count(LazyHTML.query(doc, "a > svg")) == 1
    end
  end

  describe "loading_button/1" do
    test "shows the label and icon when idle" do
      doc =
        render_doc(fn assigns ->
          ~H"""
          <Buttons.loading_button icon="hero-check" size={:lg} variant={:success}>
            Save
          </Buttons.loading_button>
          """
        end)

      assert attr_of(doc, "button", "disabled") == []
      assert "action-button--lg" in classes(doc, "button")
      assert "action-button--success" in classes(doc, "button")
      assert Enum.count(LazyHTML.query(doc, "button > svg")) == 1
      assert doc |> LazyHTML.query("button") |> LazyHTML.text() |> String.trim() == "Save"
    end

    test "disables itself and swaps label and icon for the loading text" do
      doc =
        render_doc(fn assigns ->
          ~H"""
          <Buttons.loading_button loading loading_text="Saving..." icon="hero-check">
            Save
          </Buttons.loading_button>
          """
        end)

      assert attr_of(doc, "button", "disabled") == [""]
      assert doc |> LazyHTML.query("button > span") |> LazyHTML.text() == "Saving..."
      refute doc |> LazyHTML.query("button") |> LazyHTML.text() =~ "Save\n"
      # Only the spinner remains: the leading icon gives way to it.
      assert [class] = attr_of(doc, "button > svg", "class")
      assert class =~ "spinner"
    end
  end

  describe "icon_button/1" do
    test "uses the label as accessible name and tooltip" do
      doc =
        render_doc(fn assigns ->
          ~H"""
          <Buttons.icon_button icon="hero-trash" label="Remove time off" variant={:danger} />
          """
        end)

      assert attr_of(doc, "button", "aria-label") == ["Remove time off"]
      assert attr_of(doc, "button", "title") == []

      assert doc |> LazyHTML.query("[role=tooltip]") |> LazyHTML.text() |> String.trim() ==
               "Remove time off"

      assert attr_of(doc, "button", "type") == ["button"]
      assert classes(doc, "button") == ["icon-button", "icon-button--danger", "icon-button--md"]
      assert attr_of(doc, "button > svg", "aria-hidden") == ["true"]
      assert doc |> LazyHTML.query("button") |> LazyHTML.text() |> String.trim() == ""
    end

    test "renders the size and variant modifiers and passes attributes through" do
      doc =
        render_doc(fn assigns ->
          ~H"""
          <Buttons.icon_button
            icon="hero-pencil-square"
            label="Edit"
            size={:sm}
            variant={:warning}
            disabled
            phx-click="edit"
          />
          """
        end)

      assert classes(doc, "button") == ["icon-button", "icon-button--warning", "icon-button--sm"]
      assert [icon_class] = attr_of(doc, "button > svg", "class")
      assert icon_class =~ "w-4 h-4"
      assert attr_of(doc, "button", "phx-click") == ["edit"]
      assert attr_of(doc, "button", "disabled") == [""]
    end
  end

  describe "icon_button/1 loading" do
    test "shows the spinner in place of the icon, at the icon's size, and stays pressable" do
      doc =
        render_doc(fn assigns ->
          ~H"""
          <Buttons.icon_button
            icon="hero-arrow-path"
            label="Refresh"
            size={:sm}
            loading
            phx-click="refresh"
          />
          """
        end)

      assert [spinner_class] = attr_of(doc, "button > svg", "class")
      assert spinner_class =~ "spinner"
      assert spinner_class =~ "w-4 h-4"
      assert attr_of(doc, "button", "aria-busy") == ["true"]
      assert attr_of(doc, "button", "aria-label") == ["Refresh"]
      assert attr_of(doc, "button", "disabled") == []
      assert attr_of(doc, "button", "phx-click") == ["refresh"]
    end

    test "shows the icon alone otherwise" do
      doc =
        render_doc(fn assigns ->
          ~H"""
          <Buttons.icon_button icon="hero-arrow-path" label="Refresh" loading={false} />
          """
        end)

      assert [icon_class] = attr_of(doc, "button > svg", "class")
      refute icon_class =~ "spinner"
      assert attr_of(doc, "button", "aria-busy") == []
    end
  end

  describe "icon_button/1 tooltip" do
    test "keeps the action as the accessible name and puts the reason in the tooltip" do
      doc =
        render_doc(fn assigns ->
          ~H"""
          <Buttons.icon_button
            id="copy"
            icon="hero-clipboard"
            label="Copy link"
            tooltip="Publish the page to share its link"
            aria-disabled="true"
          />
          """
        end)

      assert attr_of(doc, "button", "aria-label") == ["Copy link"]
      assert attr_of(doc, "button", "aria-describedby") == ["copy-tip"]
      assert attr_of(doc, "button", "title") == []

      assert doc |> LazyHTML.query("#copy-tip") |> LazyHTML.text() |> String.trim() ==
               "Publish the page to share its link"

      assert attr_of(doc, "button", "aria-disabled") == ["true"]
      assert attr_of(doc, "button", "disabled") == []
    end
  end

  describe "button_classes/2" do
    test "gives a non-button element the look of an action button" do
      assert Buttons.button_classes(:secondary, :sm) == [
               "action-button",
               "action-button--secondary",
               "action-button--sm"
             ]

      assert Buttons.button_classes(:danger_soft) == [
               "action-button",
               "action-button--danger-soft",
               nil
             ]
    end

    test "rejects an unknown variant rather than emitting a class nothing styles" do
      # Through a list, as the type checker already refuses the literal call.
      for variant <- [:brand] do
        assert_raise FunctionClauseError, fn -> Buttons.button_classes(variant, :md) end
      end
    end
  end

  describe "use CoreComponents" do
    test "names only real components of the submodule that renders them" do
      components = CoreComponents.components()

      assert map_size(components) > 20

      missing =
        for {name, module} <- components,
            not Map.has_key?(module.__components__(), name) and
              name != :dropdown_divider,
            do: name

      assert missing == []
    end
  end
end
