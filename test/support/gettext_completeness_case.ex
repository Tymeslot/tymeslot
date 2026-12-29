defmodule Tymeslot.GettextCompletenessCase do
  @moduledoc """
  Shared ExUnit case enforcing that every gettext domain is fully and safely translated
  into every supported locale.

  Listing a locale in `config :tymeslot, :locales` is a promise: it appears in the
  language switcher, so every string a user can reach must exist in it. This case is
  what makes that promise checkable, for whichever `priv/gettext` directory the caller
  points it at. Each repository `use`s it with its own `:gettext_path`; the domains
  under test differ, the rules do not.

  The gates, all derived from what is actually on disk, so a newly-wrapped domain or a
  newly-added locale is covered without editing this file:

    * **Structure**: every supported locale carries a `.po` for every `.pot` template,
      with valid `Language:` and `Plural-Forms:` headers.
    * **Consistency**: every locale's messages match the `.pot` template exactly,
      English included. CI's `mix gettext.extract --check-up-to-date` compares the
      templates against source; this compares the catalogues against the templates.
      Together they close the chain, so an extract without `--merge` cannot leave a
      new string silently untranslated everywhere. A template with no messages fails,
      unless the caller lists its domain in `:empty_domains` (a domain created ahead
      of its first string); a listed domain must then stay empty, so the listing
      fails the moment the first string lands and is removed with it.
    * **Source language**: the default locale's msgstrs are all empty. The msgid *is*
      the English copy, so a filled English msgstr is either a redundant duplicate
      that can drift from the source, or a sign the msgid is a key rather than text.
    * **No key-style msgids**: a msgid such as `"meeting_confirmed"` renders verbatim
      wherever a translation is missing, English included. Write the English text.
    * **Completeness**: no empty `msgstr` in any locale other than the default. A
      booking-only locale (offered on booking pages but not in the dashboard) is held to
      this in the `:booking_only_domains` only, the domains a guest can see; its other
      catalogues must exist but may stay empty, and those strings fall back to English.
      Every other gate applies to it in full, and its findings read
      `nl (booking-only)/domain: ...`. A partial locale (an admin locale the caller
      offers on only some of the app's surfaces) is held to it in the domains the
      caller names for it, the same way, and its findings read `xx (partial)/...`.
    * **No fuzzy entries**: gettext *serves* a fuzzy translation rather than falling
      back to the msgid, so a stale fuzzy msgstr ships as though it were correct.
    * **Placeholders**: a translation carries exactly its msgid's placeholders (a plural
      form may leave some out, and may always use `count`). An unknown `%{name}` raises
      at render time, and only in that locale, so it would otherwise surface as a crash
      in production; a dropped one silently loses the value it carried.
    * **Plural forms**: every plural entry carries exactly as many msgstrs as its
      catalogue's `nplurals`.
    * **Typography**: no French msgstr writes an elision with the ASCII apostrophe;
      the French glossary requires ’ (U+2019), and a mix of both shows on one page.
    * **Form of address**: in the guest domains (`:booking_only_domains`) of a language
      with a second form (`config :tymeslot, :address_forms`), a translation whose
      English says *you*, *your* or *please*, or which uses the language's usual form,
      offers both as `<<usual|other>>`, or carries a translator comment, never both:
      `# one form` where the translation addresses nobody, `# host only` where only the
      host reads it. A marked one leaves no word of the usual form outside its markers or
      in a second text that differs from the first, marks every form of a plural or
      none, and spaces its two texts alike. No word of the second form stands in the
      text the usual form reads. A marker in any other catalogue fails. The
      placeholder, completeness and apostrophe gates read both texts of a marker, and
      `:backend` must be a backend that reads them.
    * **Catalogue size**: no domain holds more than `:max_msgids` messages (default
      200). Catalogues are kept small on purpose, so a change to one area of the app
      means reading one small file; a domain past the limit should be split by area.

  Parsing goes through `Expo`, not a line scanner, so a corrupt or truncated `.po` fails
  here rather than at compile time.

  ## Usage

      defmodule MyApp.GettextCompletenessTest do
        use Tymeslot.GettextCompletenessCase,
          gettext_path: Path.expand("../../priv/gettext", __DIR__),
          backend: MyAppWeb.Gettext,
          booking_only_domains: ["booking"],
          async: true

        @moduletag :utils
      end

  `:booking_only_domains` (a list, evaluated in the calling module) names the guest
  domains. It brings the booking-only locales into scope and is where a second form of
  address is required; without it only the admin locales are checked and no marker is
  allowed, as in a repository whose catalogues no guest reads. Core passes
  `TymeslotWeb.Gettext.Audience.guest_domains()`.

  `:backend` is the Gettext backend that compiles these catalogues, required with
  `:booking_only_domains`: one without
  `TymeslotWeb.Gettext.AddressFormInterpolation` would show guests the markers.

  `:partial_locales` (a map from admin locale to the domains it must translate,
  evaluated in the calling module like `:booking_only_domains`) relaxes completeness
  for those locales alone.

  `:moduletag` is deliberately not an option here: it must appear literally in the
  calling module's own body (as above) so `CredoChecks.TestModuleTagRequired` can see it;
  the check inspects a test file's direct AST and cannot look inside a `use` macro.
  """

  @default_max_msgids 200

  defmacro __using__(opts) do
    # `gettext_path` typically reads `Path.expand("../../priv/gettext", __DIR__)` at
    # the call site; `__DIR__` there must resolve to the *caller's* file, not this
    # module's, so the expression arrives unevaluated and is evaluated against
    # `__CALLER__`'s environment rather than read directly off `opts`.
    {gettext_path, _bindings} =
      Code.eval_quoted(Keyword.fetch!(opts, :gettext_path), [], __CALLER__)

    async = Keyword.fetch!(opts, :async)
    max_msgids = Keyword.get(opts, :max_msgids, @default_max_msgids)
    booking_only_domains = Keyword.get(opts, :booking_only_domains)
    partial_locales = Keyword.get(opts, :partial_locales, Macro.escape(%{}))
    backend = Keyword.get(opts, :backend)

    if booking_only_domains && !backend do
      raise ArgumentError,
            ":backend is required with :booking_only_domains: pass the Gettext backend " <>
              "that compiles these catalogues, so that guests are not shown its markers"
    end

    {empty_domains, _bindings} =
      Code.eval_quoted(Keyword.get(opts, :empty_domains, []), [], __CALLER__)

    # Every extracted domain, derived from the `.pot` templates so a domain is covered
    # the moment it is first extracted; there is no allowlist to forget to update.
    # One consistency test per domain is spliced in via a nested quote, since the outer
    # `quote` below cannot itself `unquote/1` a loop variable bound inside it.
    domains =
      gettext_path
      |> Path.join("*.pot")
      |> Path.wildcard()
      |> Enum.map(&Path.basename(&1, ".pot"))
      |> Enum.sort()

    # A listed domain with no template would exempt nothing and check nothing,
    # so a typo or a removed domain fails the build rather than passing quietly.
    case Enum.reject(empty_domains, &(&1 in domains)) do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              ":empty_domains names #{inspect(unknown)}, which has no .pot template " <>
                "in #{gettext_path}"
    end

    msgid_consistency_tests =
      for domain <- domains do
        quote do
          test unquote("every locale matches the #{domain}.pot template"),
               %{catalogues: catalogues} do
            domain = unquote(domain)
            template_keys = Catalogue.template_keys(catalogues, domain)

            if unquote(domain in empty_domains) do
              assert template_keys == [],
                     "#{domain}.pot has messages now; remove it from :empty_domains"
            else
              refute template_keys == [], "#{domain}.pot has no messages"
            end

            for locale <- Catalogue.locales(catalogues) do
              {missing, extra} = Catalogue.template_drift(catalogues, locale, domain)

              assert missing == [], """
              Locale '#{locale}' is missing messages from #{domain}.pot:
              #{Catalogue.format_list(missing)}

              Run `mix gettext.extract --merge` to sync the catalogues.
              """

              assert extra == [], """
              Locale '#{locale}' has messages not in #{domain}.pot:
              #{Catalogue.format_list(extra)}

              Run `mix gettext.extract --merge` to sync the catalogues.
              """
            end
          end
        end
      end

    address_form_tests = address_form_tests(backend)

    quote do
      use ExUnit.Case, async: unquote(async)

      alias Tymeslot.GettextCompletenessCase.AddressForms
      alias Tymeslot.GettextCompletenessCase.Catalogue

      @gettext_path unquote(gettext_path)
      @booking_only_domains unquote(booking_only_domains)
      @partial_locales unquote(partial_locales)
      @domains unquote(domains)
      @max_msgids unquote(max_msgids)

      setup_all do
        %{
          catalogues:
            Catalogue.load(@gettext_path, @domains,
              booking_only_domains: @booking_only_domains,
              partial_locales: @partial_locales
            )
        }
      end

      describe "structure" do
        test "every supported locale has a .po for every domain", %{catalogues: catalogues} do
          assert Catalogue.missing_catalogues(catalogues) == []
        end

        test "every booking-only and partial-locale domain has a template", %{
          catalogues: catalogues
        } do
          assert Catalogue.unknown_required_domains(catalogues) == []
        end

        test "every .po has valid headers", %{catalogues: catalogues} do
          assert Catalogue.header_problems(catalogues) == []
        end

        test "no domain exceeds the catalogue size limit", %{catalogues: catalogues} do
          oversized = Catalogue.oversized(catalogues, @max_msgids)

          assert oversized == [], """
          Domains over the #{@max_msgids}-message limit:
          #{Catalogue.format_list(oversized)}

          Split each one by app area into smaller domains, so a change to one area means
          reading one small catalogue.
          """
        end
      end

      describe "msgid consistency across locales" do
        unquote(msgid_consistency_tests)
      end

      describe "source language" do
        test "the default locale leaves every msgstr empty", %{catalogues: catalogues} do
          filled = Catalogue.filled_source_msgstrs(catalogues)

          assert filled == [], """
          #{length(filled)} filled msgstrs in the default locale. The msgid is the English
          copy; blank these, and change the source string instead if the English is wrong:
          #{Catalogue.format_list(filled)}
          """
        end

        test "no msgid is a key rather than English text", %{catalogues: catalogues} do
          keys = Catalogue.key_style_msgids(catalogues)

          assert keys == [], """
          Key-style msgids render verbatim wherever a translation is missing, English
          included. Use the English text as the msgid:
          #{Catalogue.format_list(keys)}
          """
        end
      end

      describe "completeness" do
        test "no untranslated entries in any domain, in any non-default locale", %{
          catalogues: catalogues
        } do
          gaps = Catalogue.untranslated(catalogues)

          assert gaps == [], """
          #{length(gaps)} untranslated entries.

          Every locale in `config :tymeslot, :locales` must be fully translated: it is
          offered in the language switcher, so an empty msgstr ships English to a user who
          asked for another language. A `booking_only:` locale must be fully translated in
          the guest domains only, and a partial locale in the domains named for it, so no
          other domain is listed for either.

          #{Catalogue.format_list(gaps)}
          """
        end

        test "no fuzzy entries in any locale", %{catalogues: catalogues} do
          fuzzy = Catalogue.fuzzy(catalogues)

          assert fuzzy == [], """
          Fuzzy entries found. Gettext SERVES a fuzzy translation, it does not fall back to
          the msgid, so these ship stale text as though it were correct.

          `mix gettext.extract --merge` marks an entry fuzzy when a msgid changed and it
          copied the old msgstr across. Correct each translation (or blank the msgstr) and
          delete the `, fuzzy` flag.

          #{Catalogue.format_list(fuzzy)}
          """
        end
      end

      unquote(address_form_tests)

      describe "translation safety" do
        test "translations carry exactly the placeholders their msgid defines", %{
          catalogues: catalogues
        } do
          mismatched = Catalogue.placeholder_mismatches(catalogues)

          assert mismatched == [], """
          Translations whose placeholders differ from their msgid's. An unknown one raises
          at render time, in that locale only; a dropped one loses the value it carried:
          #{Catalogue.format_list(mismatched)}
          """
        end

        test "French translations use the typographic apostrophe", %{catalogues: catalogues} do
          ascii = Catalogue.ascii_apostrophes(catalogues)

          assert ascii == [], """
          French msgstrs with an ASCII apostrophe between letters. The French glossary
          requires ’ (U+2019): write l’organisateur, not l'organisateur.
          #{Catalogue.format_list(ascii)}
          """
        end

        test "plural entries carry one msgstr per plural form", %{catalogues: catalogues} do
          mismatched = Catalogue.plural_count_mismatches(catalogues)

          assert mismatched == [], """
          Plural entries whose msgstr count does not match the catalogue's `nplurals`:
          #{Catalogue.format_list(mismatched)}
          """
        end
      end
    end
  end

  # The form-of-address gates, spliced into the case `__using__/1` builds.
  defp address_form_tests(backend) do
    backend_test = backend_test(backend)

    quote do
      describe "form of address" do
        unquote(backend_test)

        test "guest translations that address the reader offer both forms", %{
          catalogues: catalogues
        } do
          unmarked = AddressForms.unmarked(catalogues)

          assert unmarked == [], """
          Translations that address the reader in one form only. Write the words that
          differ as `<<usual|other>>`, or add a translator comment above the entry:
          `# one form` if it uses no word of the usual form and reads the same in both,
          `# host only` if no guest reads it. A word that only looks like an address
          (German Sie for they) goes into a marker, `<<Sie|Sie>>`:
          #{Catalogue.format_list(unmarked)}
          """
        end

        test "no word of the usual form is left outside the markers", %{
          catalogues: catalogues
        } do
          outside = AddressForms.outside_markers(catalogues)

          assert outside == [], """
          Marked translations with a word of the usual form outside every marker, so it
          stays as it is in the other form. Move it into a marker; a word that only looks
          like an address (German Sie for they) goes into one with the same text on both
          sides, `<<Sie|Sie>>`:
          #{Catalogue.format_list(outside)}
          """
        end

        test "no second text keeps a word of the usual form", %{catalogues: catalogues} do
          second = AddressForms.in_second_text(catalogues)

          assert second == [], """
          Markers whose second text has a word of the usual form. Reword it, or, for a
          word that addresses nobody, give it a marker of its own with the same text on
          both sides, `<<Sie|Sie>>`:
          #{Catalogue.format_list(second)}
          """
        end

        test "no word of the second form is read in the usual one", %{catalogues: catalogues} do
          first = AddressForms.in_first_text(catalogues)

          assert first == [], """
          Translations with a word of the second form outside every marker or in a first
          text, so a reader of the usual form gets it. Move it into a second text:
          #{Catalogue.format_list(first)}
          """
        end

        test "a plural has a marker in every form or in none", %{catalogues: catalogues} do
          partly = AddressForms.partly_marked_plurals(catalogues)

          assert partly == [], """
          Plurals with a marker in some forms only. Mark the others too; a form that
          reads the same in both is written `<<x|x>>`:
          #{Catalogue.format_list(partly)}
          """
        end

        test "the two texts of a marked translation are spaced alike", %{
          catalogues: catalogues
        } do
          uneven = AddressForms.uneven_spacing(catalogues)

          assert uneven == [], """
          Translations with a doubled, leading or trailing space in one form only. Move
          the space inside the marker, beside the words it belongs to:
          #{Catalogue.format_list(uneven)}
          """
        end

        test "no translation is both marked and said to need no marker", %{
          catalogues: catalogues
        } do
          both = AddressForms.marked_and_commented(catalogues)

          assert both == [], """
          Entries with a `<<usual|other>>` marker and the comment `# one form` or
          `# host only`. Remove the comment, or the marker if the comment is right:
          #{Catalogue.format_list(both)}
          """
        end

        test "markers appear only where a second form is read", %{catalogues: catalogues} do
          misplaced = AddressForms.misplaced(catalogues)

          assert misplaced == [], """
          Markers where no reader gets a second form: the language is not in
          `config :tymeslot, :address_forms`, or the domain is not a guest one. Write the
          usual form alone, or list the language once its second form is complete:
          #{Catalogue.format_list(misplaced)}
          """
        end
      end
    end
  end

  defp backend_test(nil), do: nil

  defp backend_test(backend) do
    quote do
      test "the backend reads the markers" do
        interpolation = unquote(backend).__gettext__(:interpolation)

        assert interpolation == TymeslotWeb.Gettext.AddressFormInterpolation, """
        #{inspect(unquote(backend))} interpolates with #{inspect(interpolation)}, so it
        would show a guest the `<<usual|other>>` markers as text. Pass
        `interpolation: TymeslotWeb.Gettext.AddressFormInterpolation` to its
        `use Gettext.Backend`.
        """
      end
    end
  end
end
