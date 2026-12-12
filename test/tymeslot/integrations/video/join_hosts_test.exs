defmodule Tymeslot.Integrations.Video.JoinHostsTest do
  use ExUnit.Case, async: true

  @moduletag :video
  @moduletag :security

  alias Tymeslot.Integrations.Video.JoinHosts

  describe "host/1" do
    test "is the lower-cased host without port or trailing dot" do
      assert JoinHosts.host("https://Meet.Example.org.:8443/room?x=1#y") == "meet.example.org"
      assert JoinHosts.host("http://[::1]:4000/room") == "[::1]"
    end

    test "is the host a browser opens when the link is built to mislead" do
      # The userinfo runs to the last "@".
      assert JoinHosts.host("https://zoom.us@evil.example/j/1") == "evil.example"
      # A backslash ends the authority, so the "@zoom.us" is path.
      assert JoinHosts.host("https://evil.example\\@zoom.us/j/1") == "evil.example"
      # A browser drops tabs and newlines before reading the link.
      assert JoinHosts.host("https://evil.exa\tmple/j/1") == "evil.example"
    end

    test "spells an internationalised host in punycode, so a lookalike cannot pass" do
      # The "о"s are Cyrillic.
      assert JoinHosts.host("https://zооm.us/j/1") == "xn--zm-fmca.us"
      assert JoinHosts.host("https://Bücher.example.:443/room") == "xn--bcher-kva.example"
    end

    test "reads full-width letters and full stops as a browser does" do
      assert JoinHosts.host("https://zoom。us/j/1") == "zoom.us"
      assert JoinHosts.host("https://zoom．us/j/1") == "zoom.us"
      assert JoinHosts.host("https://zoom｡us/j/1") == "zoom.us"
      assert JoinHosts.host("https://ＺＯＯＭ.us/j/1") == "zoom.us"
      assert JoinHosts.host("https://evil.example。/j/1") == "evil.example"
    end

    test "percent-encodes a non-ASCII host no browser would open" do
      # A full-width "@" maps to "@", which a host cannot hold.
      assert JoinHosts.host("https://zoom＠evil.example/j/1") == "zoom%EF%BC%A0evil.example"
      assert JoinHosts.host("https://。/j/1") == "%E3%80%82"
    end

    test "is nil for anything but an http(s) link with a host" do
      assert JoinHosts.host(nil) == nil
      assert JoinHosts.host("mailto:host@example.com") == nil
      assert JoinHosts.host("javascript:alert(1)") == nil
      assert JoinHosts.host("https://") == nil
    end
  end

  describe "service/1 and known?/1" do
    test "know a service's domain and its subdomains" do
      assert JoinHosts.service("https://zoom.us/j/1") == "Zoom"
      assert JoinHosts.service("https://acme.zoom.us/j/1") == "Zoom"
      assert JoinHosts.service("https://meet.google.com/abc-defg-hij") == "Google Meet"
      assert JoinHosts.service("https://teams.microsoft.com/l/meetup-join/1") == "Microsoft Teams"
      assert JoinHosts.service("https://acme.webex.com/meet/1") == "Webex"
      assert JoinHosts.service("https://meet.jit.si/Room") == "Jitsi Meet"
      assert JoinHosts.known?("https://8x8.vc/acme/room")
    end

    test "never match on a substring" do
      refute JoinHosts.known?("https://zoom.us.example.org/j/1")
      refute JoinHosts.known?("https://notzoom.us/j/1")
      refute JoinHosts.known?("https://jit.si.example.org/room")
      refute JoinHosts.known?("https://example.org/meet.google.com")
      refute JoinHosts.known?("https://google.com/meet")
    end

    test "know no host a disguised or unusual link names" do
      refute JoinHosts.known?("https://user@zoom.us/j/1")
      refute JoinHosts.known?("https://evil.example\\@zoom.us/j/1")
      refute JoinHosts.known?("https://{{meeting_id}}.zoom.us/j/1")
      refute JoinHosts.known?("https://zo%6Fm.us/j/1")
      refute JoinHosts.known?("https://zооm.us/j/1")
      refute JoinHosts.known?("https://self-hosted.example.org/room")
      refute JoinHosts.known?(nil)
    end

    test "allow a port and a trailing dot on a known host" do
      assert JoinHosts.known?("https://meet.jit.si:443/room")
      assert JoinHosts.known?("https://zoom.us./j/1")
    end
  end
end
