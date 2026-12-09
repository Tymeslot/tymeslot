defmodule TymeslotWeb.AnalyticsPreconnectTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import Tymeslot.ConfigTestHelpers

  alias TymeslotWeb.Layouts

  @moduletag :components
  @moduletag :analytics

  defp render do
    (&Layouts.analytics_preconnect/1)
    |> render_component(%{})
    |> String.trim()
  end

  describe "analytics_preconnect/1" do
    test "emits a preconnect hint for a configured external tracker origin" do
      with_scoped_config(:tymeslot, :analytics_providers, [
        %{
          provider: :umami,
          script_url: "https://analytics.example.com/script.js",
          website_id: "abc"
        }
      ])

      html = render()

      assert html =~ ~s(rel="preconnect")
      assert html =~ ~s(href="https://analytics.example.com")
      # Only the origin, never the full script path.
      refute html =~ "/script.js"
    end

    test "renders nothing when analytics is unconfigured" do
      with_scoped_config(:tymeslot, :analytics_providers, [])
      assert render() == ""

      without_scoped_config(:tymeslot, :analytics_providers)
      assert render() == ""
    end

    test "skips same-origin (relative) script URLs, which need no preconnect" do
      with_scoped_config(:tymeslot, :analytics_providers, [
        %{provider: :umami, script_url: "/umami.js", website_id: "abc"}
      ])

      assert render() == ""
    end

    test "preserves a non-default port in the origin" do
      with_scoped_config(:tymeslot, :analytics_providers, [
        %{
          provider: :umami,
          script_url: "https://analytics.example.com:8443/s.js",
          website_id: "abc"
        }
      ])

      assert render() =~ ~s(href="https://analytics.example.com:8443")
    end

    test "de-duplicates repeated origins across providers" do
      with_scoped_config(:tymeslot, :analytics_providers, [
        %{provider: :umami, script_url: "https://a.example.com/one.js", website_id: "x"},
        %{provider: :umami, script_url: "https://a.example.com/two.js", website_id: "y"}
      ])

      occurrences =
        render()
        |> String.split(~s(href="https://a.example.com"))
        |> length()

      # One link → the split yields exactly two fragments.
      assert occurrences == 2
    end
  end
end
