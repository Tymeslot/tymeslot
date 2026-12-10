defmodule TymeslotWeb.Live.Dashboard.EmbedSettings.HelpersTest do
  use Tymeslot.DataCase, async: true

  @moduletag :unit
  @moduletag :security

  alias Tymeslot.Profiles.ProfileSchema
  alias TymeslotWeb.Live.Dashboard.EmbedSettings.Helpers

  describe "embed_code/2" do
    test "generates inline embed code with sanitization" do
      assigns = %{username: "testuser", base_url: "https://tymeslot.com"}
      code = Helpers.embed_code("inline", assigns)

      assert code =~ "id=\"tymeslot-booking\""
      assert code =~ "data-username=\"testuser\""
      assert code =~ "src=\"https://tymeslot.com/embed.js\""
    end

    test "generates inline embed code with extra parameters" do
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        locale: "de",
        theme: "2",
        primary_color: "#14B8A6"
      }

      code = Helpers.embed_code("inline", assigns)

      assert code =~ "data-locale=\"de\""
      assert code =~ "data-theme=\"2\""
      assert code =~ "data-primary-color=\"#14b8a6\""
      refute code =~ "data-duration"
    end

    test "generates popup embed code with extra parameters" do
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        locale: "fr",
        theme: "1",
        primary_color: "#FF5733"
      }

      code = Helpers.embed_code("popup", assigns)

      # Check for presence of parameters without assuming order
      assert code =~ "TymeslotBooking.open('testuser', {"
      assert code =~ "locale: 'fr'"
      assert code =~ "primaryColor: '#ff5733'"
      assert code =~ "theme: '1'"
      refute code =~ "duration"
    end

    test "generates floating embed code with extra parameters" do
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        locale: "en",
        theme: "2"
      }

      code = Helpers.embed_code("floating", assigns)

      assert code =~ "TymeslotBooking.initFloating('testuser', {"
      assert code =~ "locale: 'en'"
      assert code =~ "theme: '2'"
    end

    test "sanitizes malicious username in embed code" do
      assigns = %{username: "<script>alert(1)</script>", base_url: "https://tymeslot.com"}
      code = Helpers.embed_code("inline", assigns)

      assert code =~ "data-username=\"invalid-username\""
      refute code =~ "<script>alert(1)</script>"
    end

    test "invalid parameters are rejected in embed code" do
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        theme: "invalid",
        primary_color: "not-a-color",
        locale: "too-long-locale-string"
      }

      code = Helpers.embed_code("inline", assigns)

      refute code =~ "data-theme"
      refute code =~ "data-primary-color"
      refute code =~ "data-locale"
    end

    test "carries a short colour in the form the booking page reads it" do
      code =
        Helpers.embed_code("inline", %{
          username: "testuser",
          base_url: "https://tymeslot.com",
          primary_color: "#ABC"
        })

      assert code =~ "data-primary-color=\"#aabbcc\""
    end

    test "generates link embed code with the booking URL" do
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        booking_url: "https://tymeslot.com/testuser"
      }

      code = Helpers.embed_code("link", assigns)

      assert code =~ ~s(<a href="https://tymeslot.com/testuser">)
      assert code =~ "Schedule a meeting"
    end

    # The strict sanitiser drops everything from `--` onwards and strips
    # `0x<hex>` runs, so these once embedded "team" and the invalid "studio-".
    for username <- ~w(team--alpha studio-0xab1) do
      test "keeps #{username} exactly as stored in every snippet that names it" do
        assigns = %{username: unquote(username), base_url: "https://tymeslot.com"}

        assert Helpers.embed_code("inline", assigns) =~
                 ~s(data-username="#{unquote(username)}")

        assert Helpers.embed_code("popup", assigns) =~
                 "TymeslotBooking.open('#{unquote(username)}'"

        assert Helpers.embed_code("floating", assigns) =~
                 "TymeslotBooking.initFloating('#{unquote(username)}'"
      end
    end

    test "returns empty string for unknown type" do
      assert Helpers.embed_code("unknown", %{}) == ""
    end
  end

  describe "embed_code/2 — a meeting type's address" do
    # `<username>/<page>/<type>`, and a type slug may be as short as one
    # character or as long as 80, where a username runs from 3 to 30.
    for address <- ["joern/coaching/deep-dive", "joern/ux", "joern/" <> String.duplicate("a", 80)] do
      test "keeps #{address} in every snippet that names it" do
        assigns = %{username: unquote(address), base_url: "https://tymeslot.com"}

        assert Helpers.embed_code("inline", assigns) =~ ~s(data-username="#{unquote(address)}")

        assert Helpers.embed_code("popup", assigns) =~
                 "TymeslotBooking.open('#{unquote(address)}'"
      end
    end

    for {address, why} <- [
          {"joern/coaching/deep-dive/more", "four segments"},
          {"jo/intro", "a username too short"},
          {"joern/" <> String.duplicate("a", 81), "a slug too long"},
          {"joern//intro", "an empty segment"},
          {"joern/intro');alert(1);//", "a slug outside the slug characters"}
        ] do
      test "refuses #{why}" do
        assigns = %{username: unquote(address), base_url: "https://tymeslot.com"}

        assert Helpers.embed_code("inline", assigns) =~ ~s(data-username="invalid-username")
      end
    end
  end

  describe "embed_code/2 — a meeting type named by its slug" do
    @type_target %{
      username: "joern/coaching",
      meeting_type: "deep-dive",
      base_url: "https://x.test"
    }

    test "rides beside the page's address in the inline snippet" do
      assert Helpers.embed_code("inline", @type_target) =~
               ~s(data-username="joern/coaching" data-meeting-type="deep-dive")
    end

    test "leads the options of the popup and the floating button" do
      assigns = Map.put(@type_target, :layout, "column")

      assert Helpers.embed_code("popup", assigns) =~
               "TymeslotBooking.open('joern/coaching', {meetingType: 'deep-dive', layout: 'column'})"

      assert Helpers.embed_code("floating", assigns) =~
               "TymeslotBooking.initFloating('joern/coaching', {meetingType: 'deep-dive', layout: 'column'})"
    end

    test "is left out of a snippet for a page's overview" do
      code = Helpers.embed_code("inline", Map.delete(@type_target, :meeting_type))

      refute code =~ "data-meeting-type"
    end

    for {slug, why} <- [
          {String.duplicate("a", 81), "a slug too long"},
          {"intro/call", "two segments"},
          {"intro');alert(1);//", "a slug outside the slug characters"}
        ] do
      test "refuses #{why}" do
        assigns = %{@type_target | meeting_type: unquote(slug)}

        assert Helpers.embed_code("inline", assigns) =~
                 ~s(data-meeting-type="invalid-meeting-type")

        assert Helpers.embed_code("popup", assigns) =~ "meetingType: 'invalid-meeting-type'"
      end
    end
  end

  describe "embed_code/2 — the link's visitor details" do
    @link %{booking_url: "https://x.test/alice"}

    test "ride in the fragment, each value percent-encoded" do
      code =
        Helpers.embed_code(
          "link",
          Map.merge(@link, %{prefill_name: " Zoë O'Neil ", prefill_email: "zoe+crm@example.com"})
        )

      assert code =~
               ~s(href="https://x.test/alice#name=Zo%C3%AB%20O%27Neil&email=zoe%2Bcrm%40example.com")
    end

    test "follow the query" do
      code =
        Helpers.embed_code("link", Map.merge(@link, %{layout: "column", prefill_name: "Ann"}))

      assert code =~ ~s(href="https://x.test/alice?layout=column#name=Ann")
    end

    test "leave out a value the booking form would refuse" do
      code =
        Helpers.embed_code(
          "link",
          Map.merge(@link, %{prefill_name: "Ann", prefill_email: "nope"})
        )

      assert code =~ ~s(href="https://x.test/alice#name=Ann")
    end

    test "leave no fragment when there are none" do
      code = Helpers.embed_code("link", Map.merge(@link, %{prefill_name: " ", prefill_email: ""}))

      assert code =~ ~s(href="https://x.test/alice")
    end
  end

  describe "embed_code/2 — customisation knobs" do
    test "inline snippet emits data-layout=column to opt into the wide canvas" do
      # Back-compat: the server now defaults every embed to the centred
      # :default layout, because snippets predating the column layout carry no
      # data-layout and must not silently flip to column on upgrade. Column is
      # therefore opt-in — a newly generated column snippet must carry the
      # explicit data-layout="column" attribute.
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        layout: "column",
        initial_height: "500",
        max_width: "1200"
      }

      code = Helpers.embed_code("inline", assigns)

      assert code =~ ~s(data-layout="column")
      assert code =~ ~s(data-initial-height="500")
      assert code =~ ~s(data-max-width="1200")
    end

    test "inline snippet omits layout/initial-height/max-width when not provided" do
      assigns = %{username: "testuser", base_url: "https://tymeslot.com"}

      code = Helpers.embed_code("inline", assigns)

      refute code =~ "data-layout"
      refute code =~ "data-initial-height"
      refute code =~ "data-max-width"
    end

    test "inline snippet omits data-layout for default (matches the server default)" do
      # The server now defaults embeds to the centred :default layout, so
      # "Default" needs no override — the snippet stays clean and the embed
      # renders centred, the same as a legacy snippet with no data-layout.
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        layout: "default"
      }

      code = Helpers.embed_code("inline", assigns)

      refute code =~ "data-layout"
    end

    test "inline snippet rejects out-of-range initial-height and max-width" do
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        initial_height: "50",
        max_width: "9999"
      }

      code = Helpers.embed_code("inline", assigns)

      refute code =~ "data-initial-height"
      refute code =~ "data-max-width"
    end

    test "inline snippet rejects non-numeric initial-height and max-width" do
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        initial_height: "tall",
        max_width: "wide"
      }

      code = Helpers.embed_code("inline", assigns)

      refute code =~ "data-initial-height"
      refute code =~ "data-max-width"
    end

    test "popup snippet emits layout: 'column' to opt into the wide canvas" do
      # Same reasoning as inline: the server defaults embeds to centred, so
      # column is opt-in and the JS options must carry it explicitly.
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        layout: "column",
        max_width: "1200"
      }

      code = Helpers.embed_code("popup", assigns)

      assert code =~ "layout: 'column'"
      assert code =~ "maxWidth: 1200"
    end

    test "popup snippet omits layout for default (matches the server default)" do
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        layout: "default"
      }

      code = Helpers.embed_code("popup", assigns)

      refute code =~ "layout:"
    end

    test "popup snippet emits maxWidth as a bare number, not a string" do
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        max_width: "900"
      }

      code = Helpers.embed_code("popup", assigns)

      assert code =~ "maxWidth: 900"
      refute code =~ "maxWidth: '900'"
    end

    test "floating snippet emits layout: 'column' to opt into the wide canvas" do
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        layout: "column",
        max_width: "1100"
      }

      code = Helpers.embed_code("floating", assigns)

      assert code =~ "layout: 'column'"
      assert code =~ "maxWidth: 1100"
    end

    test "floating snippet omits layout for default (matches the server default)" do
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        layout: "default"
      }

      code = Helpers.embed_code("floating", assigns)

      refute code =~ "layout:"
    end

    test "link snippet appends ?layout=column when column layout is selected" do
      assigns = %{
        booking_url: "https://tymeslot.com/testuser",
        layout: "column"
      }

      code = Helpers.embed_code("link", assigns)

      assert code =~ ~s(href="https://tymeslot.com/testuser?layout=column")
    end

    test "link snippet adds no query string for the default layout" do
      assigns = %{
        booking_url: "https://tymeslot.com/testuser",
        layout: "default"
      }

      code = Helpers.embed_code("link", assigns)

      assert code =~ ~s(href="https://tymeslot.com/testuser")
      refute code =~ "?layout"
    end

    test "invalid layout values are silently dropped" do
      assigns = %{
        username: "testuser",
        base_url: "https://tymeslot.com",
        layout: "mosaic"
      }

      code = Helpers.embed_code("inline", assigns)

      refute code =~ "data-layout"
    end
  end

  describe "embed_code/2 — language parameter" do
    test "inline snippet emits data-locale when a language is chosen" do
      assigns = %{username: "alice", base_url: "https://x.test", locale: "de"}

      code = Helpers.embed_code("inline", assigns)

      assert code =~ ~s(data-locale="de")
    end

    test "inline snippet omits data-locale for the empty (Automatic) value" do
      assigns = %{username: "alice", base_url: "https://x.test", locale: ""}

      code = Helpers.embed_code("inline", assigns)

      refute code =~ "data-locale"
    end

    test "inline snippet omits data-locale when the locale key is absent" do
      assigns = %{username: "alice", base_url: "https://x.test"}

      code = Helpers.embed_code("inline", assigns)

      refute code =~ "data-locale"
    end

    test "popup snippet is a plain link to the booking page and never a native alert" do
      code =
        Helpers.embed_code("popup", %{
          username: "alice",
          base_url: "https://x.test",
          booking_url: "https://x.test/alice"
        })

      assert code =~ ~s(<a href="https://x.test/alice" target="_blank" rel="noopener")

      assert code =~
               "if(window.TymeslotBooking){event.preventDefault();TymeslotBooking.open('alice'"

      refute code =~ "alert("
      refute code =~ "<button"
    end

    test "popup snippet link carries the layout and language, HTML-attribute-escaped" do
      code =
        Helpers.embed_code("popup", %{
          username: "alice",
          base_url: "https://x.test",
          booking_url: "https://x.test/alice",
          layout: "column",
          locale: "de"
        })

      assert code =~ ~s(href="https://x.test/alice?layout=column&amp;locale=de")
    end

    test "popup snippet link escapes a hostile booking URL out of the attribute" do
      code =
        Helpers.embed_code("popup", %{
          username: "alice",
          base_url: "https://x.test",
          booking_url: ~s(https://x.test/alice" onfocus="x)
        })

      refute code =~ ~s(" onfocus=")
      assert code =~ "&quot; onfocus=&quot;x"
    end

    test "popup snippet falls back to the public page when no booking URL is known" do
      code = Helpers.embed_code("popup", %{username: "alice", base_url: "https://x.test"})

      assert code =~ ~s(href="https://x.test/alice")
    end

    test "popup snippet emits locale in the JS options" do
      assigns = %{username: "alice", base_url: "https://x.test", locale: "de"}

      code = Helpers.embed_code("popup", assigns)

      assert code =~ "locale: 'de'"
    end

    test "link snippet threads both layout and locale into the query string" do
      assigns = %{
        booking_url: "https://x.test/alice",
        locale: "de",
        layout: "column"
      }

      code = Helpers.embed_code("link", assigns)

      assert code =~ ~s(href="https://x.test/alice?layout=column&locale=de")
    end

    test "link snippet adds no query string when locale and layout are defaults" do
      assigns = %{
        booking_url: "https://x.test/alice",
        locale: "",
        layout: "default"
      }

      code = Helpers.embed_code("link", assigns)

      assert code =~ ~s(href="https://x.test/alice")
      refute code =~ "?"
    end

    test "an Auto popup or link snippet's text is in a language the organiser offers" do
      # The booking pages fall back to English, which this organiser's page,
      # offered only in German, is never shown in.
      profile = %ProfileSchema{offer_all_locales: false, content_locale: "de"}
      options = %{username: "alice", base_url: "https://x.test", locale: "", profile: profile}

      assert Helpers.embed_code("popup", options) =~ ">Termin buchen</a>"

      assert Helpers.embed_code("link", Map.put(options, :booking_url, "https://x.test/alice")) =~
               ">Termin vereinbaren</a>"
    end

    test "a regional locale is written as a BCP 47 tag in every snippet" do
      options = %{
        username: "alice",
        base_url: "https://x.test",
        booking_url: "https://x.test/alice",
        locale: "pt_PT"
      }

      inline = Helpers.embed_code("inline", options)
      assert inline =~ ~s(data-locale="pt-PT")
      refute inline =~ "pt_PT"

      popup = Helpers.embed_code("popup", options)
      assert popup =~ "locale: 'pt-PT'"
      refute popup =~ "pt_PT"

      link = Helpers.embed_code("link", Map.put(options, :layout, "column"))
      assert link =~ ~s(href="https://x.test/alice?layout=column&locale=pt-PT")
      refute link =~ "pt_PT"
    end

    test "the popup and link text of a regional locale are in that locale, not in English" do
      options = %{username: "alice", base_url: "https://x.test", locale: "pt_PT"}

      {popup_text, link_text} =
        Gettext.with_locale(TymeslotWeb.Gettext, "pt_PT", fn ->
          {Gettext.dgettext(TymeslotWeb.Gettext, "embed", "Book a Meeting"),
           Gettext.dgettext(TymeslotWeb.Gettext, "embed", "Schedule a meeting")}
        end)

      refute popup_text == "Book a Meeting"
      refute link_text == "Schedule a meeting"

      assert Helpers.embed_code("popup", options) =~ ">#{popup_text}</a>"

      assert Helpers.embed_code("link", Map.put(options, :booking_url, "https://x.test/alice")) =~
               ">#{link_text}</a>"
    end

    test "inline snippet drops a malformed locale value" do
      # The embed locale sanitiser is a format allowlist (two-letter code with an
      # optional region suffix), so a malformed value is stripped and no
      # data-locale attribute is emitted. Supported-code enforcement lives in the
      # user-preference layer (UserSchema.locale_changeset/2), not here.
      assigns = %{username: "alice", base_url: "https://x.test", locale: "not-a-locale"}

      code = Helpers.embed_code("inline", assigns)

      refute code =~ "data-locale"
    end
  end

  describe "language_options/1" do
    test "returns one {name, code} tuple per offered locale, in the booking order" do
      options = Helpers.language_options(["nl", "de", "en"])

      # The label is the locale's own endonym, not its English name, and the
      # order is the booking languages' own (by name), not the argument's.
      assert options == [{"Deutsch", "de"}, {"English", "en"}, {"Nederlands", "nl"}]
    end

    test "leaves out a language the organiser does not offer" do
      assert Helpers.language_options(["en"]) == [{"English", "en"}]
      assert Helpers.language_options(["xx"]) == []
    end
  end
end
