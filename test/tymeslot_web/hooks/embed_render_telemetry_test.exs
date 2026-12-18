defmodule TymeslotWeb.Hooks.EmbedRenderTelemetryTest do
  @moduledoc """
  The verdict on each embedded booking page, reported as telemetry: allowed,
  the dashboard's own preview, or rejected for a reason that is a class and
  never the site that framed the page.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :hooks
  @moduletag :scheduling

  import Tymeslot.Factory
  import TymeslotWeb.Test.SocketHelpers

  alias Tymeslot.Embed.Token
  alias Tymeslot.Test.TelemetryCapture
  alias TymeslotWeb.Hooks.EmbedAuthHook

  @render [:tymeslot, :embed, :render]

  setup do
    TelemetryCapture.attach([@render])

    profile = insert(:profile, username: "embed-tel", allowed_embed_domains: ["example.com"])
    %{profile: profile}
  end

  defp mount(token, opts \\ []) do
    params = Keyword.get(opts, :params, %{})
    socket = build_socket(%{}, connected: Keyword.get(opts, :connected, true))
    EmbedAuthHook.on_mount(:default, params, %{"embed_token" => token}, socket)
  end

  defp assert_render(outcome, reason) do
    assert_received {@render, _ref, %{count: 1}, %{outcome: ^outcome, reason: ^reason} = metadata}
    assert Enum.sort(Map.keys(metadata)) == [:outcome, :reason]
    refute_received {@render, _ref, _measurements, _metadata}
  end

  describe "allowed and preview" do
    test "a page framed by an allowed site is allowed", %{profile: profile} do
      assert {:cont, _socket} = mount(Token.sign(profile.username, "https://example.com"))

      assert_render(:allowed, :none)
    end

    test "the dashboard's own preview is a preview even with no allowed site", %{profile: profile} do
      assert {:cont, _socket} =
               mount(Token.sign(profile.username, "https://staging.example"),
                 params: %{"preview" => "true"}
               )

      assert_render(:preview, :none)
    end

    test "the static render waits for the connected one and reports nothing", %{profile: profile} do
      assert {:cont, _socket} =
               mount(Token.sign(profile.username, "https://example.com"), connected: false)

      refute_received {@render, _ref, _measurements, _metadata}
    end

    test "a page with no embed token reports nothing" do
      assert {:cont, _socket} = EmbedAuthHook.on_mount(:default, %{}, %{}, build_socket())

      refute_received {@render, _ref, _measurements, _metadata}
    end
  end

  describe "rejected" do
    test "by a site the host did not allow, without naming the site", %{profile: profile} do
      assert {:halt, _socket} = mount(Token.sign(profile.username, "https://evil.example"))

      assert_render(:rejected, :origin_not_allowed)
    end

    test "for a token that names no site", %{profile: profile} do
      assert {:halt, _socket} = mount(Token.sign(profile.username))

      assert_render(:rejected, :missing_origin)
    end

    test "for a host that does not exist" do
      assert {:halt, _socket} = mount(Token.sign("nobody-here", "https://example.com"))

      assert_render(:rejected, :profile_not_found)
    end

    test "for a token that was tampered with, on the static render too" do
      assert {:halt, _socket} = mount("tampered", connected: false)

      assert_render(:rejected, :invalid_token)
    end

    test "for a token that has expired" do
      expired =
        Phoenix.Token.sign(
          TymeslotWeb.Endpoint,
          "embed_session",
          {"embed-tel", "https://example.com"},
          signed_at: System.system_time(:second) - 22_000
        )

      assert {:halt, _socket} = mount(expired)

      assert_render(:rejected, :expired_token)
    end
  end
end
