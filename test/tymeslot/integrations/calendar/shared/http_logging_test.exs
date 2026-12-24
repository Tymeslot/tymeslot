defmodule Tymeslot.Integrations.Calendar.Shared.HttpLoggingTest do
  @moduledoc """
  The calendar transports' single redaction point, so it is covered here
  directly rather than only through whichever transport happens to call it: a
  regression in either helper leaks credentials or mailbox content from every
  caller at once.
  """

  use ExUnit.Case, async: true

  @moduletag :integrations
  @moduletag :security

  alias Tymeslot.Infrastructure.Logging.Redactor
  alias Tymeslot.Integrations.Calendar.Shared.HttpLogging

  # Distinctive enough that a match cannot be a coincidence, and nowhere near a
  # real credential.
  @leak_canary "corr3ct-horse-batt3ry-staple"

  describe "loggable_url/2" do
    test "keeps the scheme and a fingerprint of the customer's host by default" do
      assert HttpLogging.loggable_url("https://mail.example.com/EWS/Exchange.asmx?a=1") ==
               "https://" <> Redactor.fingerprint("mail.example.com")
    end

    test "keeps the host of a shared provider readable" do
      assert HttpLogging.loggable_url("https://p110-caldav.icloud.com/123456/calendars/") ==
               "https://p110-caldav.icloud.com"
    end

    test "keeps the path's CalDAV structure and fingerprints what names the customer" do
      url =
        "https://dav.example.com/remote.php/dav/calendars/alice%40example.com/personal/uid-1.ics"

      logged = HttpLogging.loggable_url(url, include_path: true)

      assert logged ==
               "https://#{Redactor.fingerprint("dav.example.com")}/remote.php/dav/calendars/" <>
                 "#{Redactor.fingerprint("alice%40example.com")}/" <>
                 "#{Redactor.fingerprint("personal")}/#{Redactor.fingerprint("uid-1")}.ics"

      for secret <- ["example", "alice", "personal", "uid-1"], do: refute(logged =~ secret)
    end

    test "drops userinfo whether or not the path is kept" do
      url = "https://svc:#{@leak_canary}@dav.example.com/cal/user/"

      origin = "https://" <> Redactor.fingerprint("dav.example.com")

      assert HttpLogging.loggable_url(url) == origin

      assert HttpLogging.loggable_url(url, include_path: true) ==
               "#{origin}/#{Redactor.fingerprint("cal")}/#{Redactor.fingerprint("user")}/"
    end

    test "renders a URL with no path as its origin even when the path is wanted" do
      assert HttpLogging.loggable_url("https://dav.example.com", include_path: true) ==
               "https://" <> Redactor.fingerprint("dav.example.com")
    end

    test "reports a URL it cannot reduce rather than echoing it" do
      # What a hostname typed into a configuration field parses as: `URI.parse/1`
      # reads the whole string as a path and leaves the scheme and host nil.
      assert HttpLogging.loggable_url("mail.example.com/EWS/Exchange.asmx") ==
               "(unparseable url)"

      assert HttpLogging.loggable_url("", include_path: true) == "(unparseable url)"
    end

    test "does not raise on a URL carrying a credential it cannot reduce" do
      assert HttpLogging.loggable_url("svc:#{@leak_canary}@mail.example.com") ==
               "(unparseable url)"
    end
  end

  describe "body_excerpt/2" do
    @url "https://cloud.acme.example/remote.php/dav/calendars/alice%40acme.example/team-plans/uid-12345.ics"

    test "masks the account, path and host the server repeats" do
      excerpt =
        HttpLogging.body_excerpt(
          "File with name //calendars/alice@acme.example/team-plans/uid-12345.ics could not " <>
            "be located on Cloud.ACME.example, ask admin@acme.example",
          @url
        )

      assert excerpt ==
               "File with name //calendars/#{Redactor.fingerprint("alice%40acme.example")}/" <>
                 "#{Redactor.fingerprint("team-plans")}/#{Redactor.fingerprint("uid-12345")}.ics " <>
                 "could not be located on #{Redactor.fingerprint("cloud.acme.example")}, " <>
                 "ask a***@acme.example"
    end

    test "masks a path segment however the server spells it" do
      label = Redactor.fingerprint("alice%40acme.example")

      for spelling <- ["alice@acme.example", "alice%40acme.example", "Alice%40Acme.example"] do
        assert HttpLogging.body_excerpt("No principal #{spelling}.", @url) ==
                 "No principal #{label}."
      end

      url = "https://cloud.acme.example/calendars/alice@acme.example/"

      assert HttpLogging.body_excerpt("href=%2Fcalendars%2Falice%40acme.example%2F", url) ==
               "href=%2Fcalendars%2F#{Redactor.fingerprint("alice@acme.example")}%2F"
    end

    test "masks a name that straddles the cut" do
      body = String.duplicate("x ", 246) <> "alice@acme.example is unknown"
      excerpt = HttpLogging.body_excerpt(body, @url)

      refute excerpt =~ "alice"
      assert String.ends_with?(excerpt, Redactor.fingerprint("alice%40acme.example"))
    end

    test "masks a short path segment only where it is set apart" do
      url = "https://dav.example.com/user/cal/"
      cal = Redactor.fingerprint("cal")
      user = Redactor.fingerprint("user")

      assert HttpLogging.body_excerpt("The user has no cal at /user/cal/ or 'user'", url) ==
               "The user has no cal at /#{user}/#{cal}/ or '#{user}'"
    end

    test "leaves words that only contain a path segment alone" do
      url = "https://dav.example.com/alice/shared/"

      assert HttpLogging.body_excerpt("unshared malice, sharedness", url) ==
               "unshared malice, sharedness"
    end

    test "does not fail on a URL that is malformed or has no host" do
      assert HttpLogging.body_excerpt("No such file", "https://dav.example.com/50%/%FF/.ics") ==
               "No such file"

      assert HttpLogging.body_excerpt("No such file", "") == "No such file"
    end

    test "collapses whitespace so a multi-line error page reads as one line" do
      assert HttpLogging.body_excerpt("<error>\n  Unsupported\tmedia type\n</error>", @url) ==
               "<error> Unsupported media type </error>"
    end

    test "keeps the head of a long body and drops the tail" do
      body = String.duplicate("a", 600) <> "TAIL"

      excerpt = HttpLogging.body_excerpt(body, @url)

      assert String.starts_with?(excerpt, "aaaa")
      refute excerpt =~ "TAIL"
      assert String.length(excerpt) < String.length(body)
    end

    test "redacts a credential the server echoes back" do
      excerpt =
        HttpLogging.body_excerpt(
          ~s(<error>bad request "password": "hunter2-secret"</error>),
          @url
        )

      assert excerpt =~ "bad request"
      refute excerpt =~ "hunter2-secret"
    end

    test "reports a body that is not text rather than rendering its bytes" do
      assert HttpLogging.body_excerpt(<<0xFF, 0xFE, 0x00>>, @url) == "(non-text body)"
    end

    test "returns an empty excerpt for a body that is not a binary at all" do
      assert HttpLogging.body_excerpt(%{"parsed" => "already"}, @url) == ""
      assert HttpLogging.body_excerpt(nil, @url) == ""
    end
  end
end
