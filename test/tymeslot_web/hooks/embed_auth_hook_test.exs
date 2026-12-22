defmodule TymeslotWeb.Hooks.EmbedAuthHookTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :hooks
  @moduletag :security

  import Tymeslot.Factory
  import TymeslotWeb.Test.SocketHelpers

  alias Tymeslot.Embed.Token
  alias Tymeslot.Test.LogCapture
  alias TymeslotWeb.Hooks.EmbedAuthHook

  describe "on_mount/4 — no embed token" do
    test "continues without changes when no embed_token in session" do
      socket = build_socket()

      assert {:cont, updated_socket} =
               EmbedAuthHook.on_mount(:default, %{}, %{}, socket)

      refute Map.has_key?(updated_socket.assigns, :embedded)
    end

    test "continues without changes when embed_token is nil" do
      socket = build_socket()

      assert {:cont, updated_socket} =
               EmbedAuthHook.on_mount(:default, %{}, %{"embed_token" => nil}, socket)

      refute Map.has_key?(updated_socket.assigns, :embedded)
    end
  end

  describe "on_mount/4 — with embed token" do
    test "assigns embedded=true on disconnected render (origin check deferred)" do
      socket = build_socket()
      token = Token.sign("testuser", "https://example.com")

      assert {:cont, updated_socket} =
               EmbedAuthHook.on_mount(:default, %{}, %{"embed_token" => token}, socket)

      assert updated_socket.assigns.embedded == true
    end

    test "halts with redirect when token has no parent_origin (connected)" do
      socket = build_socket(%{}, connected: true)
      token = Token.sign("testuser")

      assert {:halt, updated_socket} =
               EmbedAuthHook.on_mount(:default, %{}, %{"embed_token" => token}, socket)

      assert updated_socket.redirected == {:redirect, %{to: "/embed-unavailable", status: 302}}
    end

    test "assigns embedded=true when parent_origin matches allowed domain" do
      user = insert(:user)

      profile =
        insert(:profile,
          user: user,
          username: "hook-sarah",
          allowed_embed_domains: ["example.com"]
        )

      socket = build_socket(%{}, connected: true)
      token = Token.sign(profile.username, "https://example.com")

      assert {:cont, updated_socket} =
               EmbedAuthHook.on_mount(:default, %{}, %{"embed_token" => token}, socket)

      assert updated_socket.assigns.embedded == true

      # The verified origin rides along so a self-issued redirect (the
      # language switcher) can rebuild the embed URL from it.
      assert updated_socket.assigns.embed_parent_origin == "https://example.com"
    end

    test "halts with redirect when parent_origin is not allowed" do
      user = insert(:user)

      profile =
        insert(:profile,
          user: user,
          username: "hook-sarah",
          allowed_embed_domains: ["example.com"]
        )

      socket = build_socket(%{}, connected: true)
      token = Token.sign(profile.username, "https://evil.com")

      assert {:halt, updated_socket} =
               EmbedAuthHook.on_mount(:default, %{}, %{"embed_token" => token}, socket)

      assert updated_socket.redirected ==
               {:redirect,
                %{to: "/embed-unavailable?parent-origin=https%3A%2F%2Fevil.com", status: 302}}
    end

    test "carries a regional locale written as a BCP 47 tag to the notice" do
      profile = insert(:profile, username: "hook-ines", allowed_embed_domains: ["example.com"])
      socket = build_socket(%{}, connected: true)
      token = Token.sign(profile.username, "https://evil.com")

      assert {:halt, updated_socket} =
               EmbedAuthHook.on_mount(
                 :default,
                 %{"locale" => "pt-PT"},
                 %{"embed_token" => token},
                 socket
               )

      assert {:redirect, %{to: to}} = updated_socket.redirected
      assert URI.decode_query(URI.parse(to).query)["locale"] == "pt_PT"
    end

    test "warns which page a refused origin was embedding" do
      profile = insert(:profile, username: "hook-rhea", allowed_embed_domains: ["example.com"])
      socket = build_socket(%{}, connected: true)
      token = Token.sign(profile.username, "https://evil.com")

      LogCapture.with_capture([scope: :test], fn ->
        EmbedAuthHook.on_mount(
          :default,
          %{"username" => profile.username},
          %{"embed_token" => token},
          socket
        )
      end)

      assert %{username: "hook-rhea", parent_origin: "https://evil.com"} =
               LogCapture.await_log("Embed auth rejected").meta
    end

    test "halts with redirect for expired token" do
      socket = build_socket(%{}, connected: true)

      expired_token =
        Phoenix.Token.sign(
          TymeslotWeb.Endpoint,
          "embed_session",
          {"testuser", "https://example.com"},
          signed_at: System.system_time(:second) - 22_000
        )

      result =
        LogCapture.with_capture([scope: :test], fn ->
          EmbedAuthHook.on_mount(
            :default,
            %{"username" => "testuser"},
            %{"embed_token" => expired_token},
            socket
          )
        end)

      assert {:halt, updated_socket} = result
      assert updated_socket.redirected == {:redirect, %{to: "/embed-unavailable", status: 302}}

      assert %{reason: :expired, username: "testuser"} =
               LogCapture.await_log("Embed auth rejected").meta
    end

    test "halts with redirect for tampered token" do
      socket = build_socket(%{}, connected: true)

      assert {:halt, updated_socket} =
               EmbedAuthHook.on_mount(:default, %{}, %{"embed_token" => "tampered"}, socket)

      assert updated_socket.redirected == {:redirect, %{to: "/embed-unavailable", status: 302}}
    end

    test "halts with redirect for tampered token on disconnected render" do
      socket = build_socket()

      assert {:halt, updated_socket} =
               EmbedAuthHook.on_mount(:default, %{}, %{"embed_token" => "tampered"}, socket)

      assert updated_socket.redirected == {:redirect, %{to: "/embed-unavailable", status: 302}}
    end

    test "halts when profile not found for token username" do
      socket = build_socket(%{}, connected: true)
      token = Token.sign("nonexistent_user", "https://example.com")

      assert {:halt, updated_socket} =
               EmbedAuthHook.on_mount(:default, %{}, %{"embed_token" => token}, socket)

      assert updated_socket.redirected ==
               {:redirect,
                %{to: "/embed-unavailable?parent-origin=https%3A%2F%2Fexample.com", status: 302}}
    end
  end

  describe "on_mount/4 — live preview (?preview=true)" do
    test "assigns embedded=true for a fresh account with no allowed domains (connected)" do
      # Regression: the dashboard "Live Preview" iframe loads the booking page
      # from tymeslot's own origin. A freshly created account has no
      # allowed_embed_domains, so without the preview exemption the connected
      # render would redirect the iframe to the embed-unavailable notice
      # instead of showing the account's own live preview.
      user = insert(:user)

      profile =
        insert(:profile, user: user, username: "freshacct", allowed_embed_domains: nil)

      socket = build_socket(%{}, connected: true)
      token = Token.sign(profile.username, "https://staging.tymeslot.app")

      assert {:cont, updated_socket} =
               EmbedAuthHook.on_mount(
                 :default,
                 %{"preview" => "true"},
                 %{"embed_token" => token},
                 socket
               )

      assert updated_socket.assigns.embedded == true
    end

    test "accepts preview=1 as well as preview=true" do
      user = insert(:user)
      profile = insert(:profile, user: user, username: "previewone", allowed_embed_domains: [])

      socket = build_socket(%{}, connected: true)
      token = Token.sign(profile.username, "https://staging.tymeslot.app")

      assert {:cont, updated_socket} =
               EmbedAuthHook.on_mount(
                 :default,
                 %{"preview" => "1"},
                 %{"embed_token" => token},
                 socket
               )

      assert updated_socket.assigns.embedded == true
    end
  end

  describe "origin_allowed?/2" do
    test "returns false for nil domains" do
      refute EmbedAuthHook.origin_allowed?("https://example.com", nil)
    end

    test "returns false for empty domain list" do
      refute EmbedAuthHook.origin_allowed?("https://example.com", [])
    end

    test "returns false for [\"none\"] domains" do
      refute EmbedAuthHook.origin_allowed?("https://example.com", ["none"])
    end

    test "matches exact domain" do
      assert EmbedAuthHook.origin_allowed?("https://example.com", ["example.com"])
    end

    test "rejects non-matching domain" do
      refute EmbedAuthHook.origin_allowed?("https://evil.com", ["example.com"])
    end

    test "matches wildcard subdomain" do
      assert EmbedAuthHook.origin_allowed?("https://sub.example.com", ["*.example.com"])
    end

    test "matches deeply nested wildcard subdomain" do
      assert EmbedAuthHook.origin_allowed?("https://a.b.example.com", ["*.example.com"])
    end

    test "wildcard does not match the bare domain itself" do
      refute EmbedAuthHook.origin_allowed?("https://example.com", ["*.example.com"])
    end

    test "rejects suffix attack (malicious-example.com vs *.example.com)" do
      refute EmbedAuthHook.origin_allowed?("https://malicious-example.com", ["*.example.com"])
    end

    test "handles malformed origin URL" do
      refute EmbedAuthHook.origin_allowed?("not-a-url", ["example.com"])
    end

    test "matches with multiple allowed domains" do
      domains = ["example.com", "*.other.com"]
      assert EmbedAuthHook.origin_allowed?("https://example.com", domains)
      assert EmbedAuthHook.origin_allowed?("https://sub.other.com", domains)
      refute EmbedAuthHook.origin_allowed?("https://evil.com", domains)
    end

    test "auto-matches www variant when bare domain is whitelisted" do
      assert EmbedAuthHook.origin_allowed?("https://www.example.com", ["example.com"])
    end

    test "auto-matches bare domain when www variant is whitelisted" do
      assert EmbedAuthHook.origin_allowed?("https://example.com", ["www.example.com"])
    end

    test "www auto-matching does not affect unrelated domains" do
      refute EmbedAuthHook.origin_allowed?("https://www.evil.com", ["example.com"])
    end

    test "www-variant matching works for domains starting with w" do
      # Regression: String.trim_leading("www.widget.com", "www.") strips character-by-character,
      # producing "idget.com" instead of "widget.com"
      assert EmbedAuthHook.origin_allowed?("https://widget.com", ["www.widget.com"])
      assert EmbedAuthHook.origin_allowed?("https://www.widget.com", ["widget.com"])
    end

    test "wildcard does not match dot-prefixed host" do
      refute EmbedAuthHook.origin_allowed?("https://.example.com", ["*.example.com"])
    end

    test "matches localhost origins on any port" do
      assert EmbedAuthHook.origin_allowed?("http://localhost:4000", ["localhost"])
    end

    test "matches http scheme for localhost" do
      assert EmbedAuthHook.origin_allowed?("http://localhost", ["localhost"])
    end

    test "matches on host only, ignoring path and query (URI.parse host extraction)" do
      # URI.parse extracts just the host, so path/query play no part in the match
      assert EmbedAuthHook.origin_allowed?("https://example.com/some/path?q=1", ["example.com"])
    end

    test "does not match uppercase origin against lowercase domain (origins are case-sensitive)" do
      # Browsers always send lowercase origins, so case-insensitive matching
      # is not required. This test documents the current behavior.
      refute EmbedAuthHook.origin_allowed?("https://EXAMPLE.COM", ["example.com"])
    end
  end

  describe "on_mount/4 — edge cases" do
    test "assigns embedded=true when www parent_origin matches bare domain allowlist (connected)" do
      user = insert(:user)

      profile =
        insert(:profile,
          user: user,
          username: "wwwtest",
          allowed_embed_domains: ["example.com"]
        )

      socket = build_socket(%{}, connected: true)
      token = Token.sign(profile.username, "https://www.example.com")

      assert {:cont, updated_socket} =
               EmbedAuthHook.on_mount(:default, %{}, %{"embed_token" => token}, socket)

      assert updated_socket.assigns.embedded == true
    end

    test "halts when profile has [\"none\"] sentinel" do
      user = insert(:user)

      profile =
        insert(:profile,
          user: user,
          username: "nonetest",
          allowed_embed_domains: ["none"]
        )

      socket = build_socket(%{}, connected: true)
      token = Token.sign(profile.username, "https://example.com")

      assert {:halt, updated_socket} =
               EmbedAuthHook.on_mount(:default, %{}, %{"embed_token" => token}, socket)

      assert updated_socket.redirected ==
               {:redirect,
                %{to: "/embed-unavailable?parent-origin=https%3A%2F%2Fexample.com", status: 302}}
    end

    test "halts when profile has empty allowed domains" do
      user = insert(:user)

      profile =
        insert(:profile, user: user, username: "emptydomains", allowed_embed_domains: [])

      socket = build_socket(%{}, connected: true)
      token = Token.sign(profile.username, "https://example.com")

      assert {:halt, updated_socket} =
               EmbedAuthHook.on_mount(:default, %{}, %{"embed_token" => token}, socket)

      assert updated_socket.redirected ==
               {:redirect,
                %{to: "/embed-unavailable?parent-origin=https%3A%2F%2Fexample.com", status: 302}}
    end

    test "halts when profile has nil allowed_embed_domains" do
      user = insert(:user)

      profile =
        insert(:profile, user: user, username: "nulldomains", allowed_embed_domains: nil)

      socket = build_socket(%{}, connected: true)
      token = Token.sign(profile.username, "https://example.com")

      assert {:halt, updated_socket} =
               EmbedAuthHook.on_mount(:default, %{}, %{"embed_token" => token}, socket)

      assert updated_socket.redirected ==
               {:redirect,
                %{to: "/embed-unavailable?parent-origin=https%3A%2F%2Fexample.com", status: 302}}
    end
  end
end
