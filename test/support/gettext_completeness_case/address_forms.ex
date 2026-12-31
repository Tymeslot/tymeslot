defmodule Tymeslot.GettextCompletenessCase.AddressForms do
  @moduledoc """
  The form-of-address checks of `Tymeslot.GettextCompletenessCase`, over the
  catalogues `Catalogue.load/3` read: the languages with a second form must
  write it wherever a guest domain addresses the reader, the markers must
  change every word that addresses them, and nothing else may carry one
  (`TymeslotWeb.Gettext.AddressFormInterpolation`).

  Each check returns a list of readable findings, as `Catalogue`'s do.
  """

  alias Expo.Message
  alias Tymeslot.GettextCompletenessCase.Catalogue
  alias TymeslotWeb.Gettext.AddressFormInterpolation

  # Reads the same in both forms.
  @one_form "one form"
  # Said to the host, who always reads the usual form.
  @host_only "host only"
  @english_address ~r/\b(?:you|your|yours|yourself|please)\b/iu
  # The words of each language's usual form, so that a translation which
  # addresses the reader is found even where its English does not. German is
  # matched capitalised: lowercase `sie` is "she" or "they".
  @usual_form %{
    "cs" => ~r/\b(?:vy|vás|vám|vámi|váš|vaš\w*)\b/iu,
    "de" => ~r/\b(?:Sie|Ihnen|Ihr(?:e[nmrs]?)?)\b/u,
    "es" => ~r/\b(?:tú|tu|tus|te|ti|contigo|tuyo|tuya|tuyos|tuyas)\b/iu,
    # The `vous` of a rendez-vous addresses nobody.
    "fr" => ~r/\b(?:(?<!rendez-)vous|votre|vos|vôtre|vôtres|veuillez)\b/iu,
    "it" => ~r/\b(?:tu|tuo|tua|tuoi|tue|te|ti)\b/iu,
    "nl" => ~r/\b(?:je|jij|jou|jouw|jouwe|jezelf|jijzelf|jouzelf)\b/iu,
    "pl" => ~r/\b(?:ty|twój|twoj\w*|twoi\w*|cię|ci|ciebie|tobą|tobie)\b/iu,
    "uk" => ~r/\b(?:ви|вас|вам|вами|ваш\w*)\b/iu
  }

  # The words of each language's second form that mean nothing else, so that one
  # every guest would read is found. Left out are words that do: Italian's
  # capitalised *La* and *Le*, Spanish *su*, Czech *ti* ("those"). Italian has
  # none left, so it is `nil` and not checked.
  @second_form %{
    "cs" => ~r/\b(?:ty|tě|tebe|tobě|tebou|tvůj|tvoj\w*|tvé\w*|tvou|tvým\w*|tvých)\b/iu,
    "de" => ~r/\b(?:du|dich|dir|dein(?:e[nmrs]?)?)\b/iu,
    "es" => ~r/\b(?:usted|ustedes)\b/iu,
    "fr" => ~r/\b(?:tu|toi|ta|tes)\b/iu,
    "it" => nil,
    "nl" => ~r/\b(?:u|uw|uwe|uzelf)\b/iu,
    "pl" => ~r/\bPaństw(?:o|a|u|em)\b/u,
    "uk" => ~r/\b(?:ти|тебе|тобі|тобою|твій|тво(?:я|є|ї|ю|го|єї|єму|єю|їй|їм|їх|їми))\b/iu
  }

  @doc """
  Guest translations that address the reader, with no marker and no
  `# host only` comment. The comment `# one form` answers for the English alone:
  a translation that uses the usual form does not read the same in both.
  """
  @spec unmarked(Catalogue.t()) :: [String.t()]
  def unmarked(catalogues) do
    check_second_form(catalogues, fn locale, message ->
      not marked?(message) and not commented?(message, @host_only) and
        (usual_form_outside_markers?(locale, message) or
           (addresses_in_english?(message) and not commented?(message, @one_form)))
    end)
  end

  @doc """
  Guest translations with a word of the second form in the text the usual form
  reads: outside every marker, or in a marker's first text.
  """
  @spec in_first_text(Catalogue.t()) :: [String.t()]
  def in_first_text(catalogues) do
    check_second_form(catalogues, fn locale, message ->
      case second_form!(locale) do
        nil ->
          false

        pattern ->
          message
          |> Catalogue.raw_msgstrs()
          |> Enum.any?(&(&1 |> AddressFormInterpolation.split!() |> elem(0) =~ pattern))
      end
    end)
  end

  @doc "Marked guest translations with a word of the usual form outside every marker."
  @spec outside_markers(Catalogue.t()) :: [String.t()]
  def outside_markers(catalogues) do
    check_second_form(catalogues, fn locale, message ->
      marked?(message) and usual_form_outside_markers?(locale, message)
    end)
  end

  @doc """
  Guest translations with a word of the usual form in a marker's second text,
  where it differs from the first. The same text on both sides says the word
  addresses nobody.
  """
  @spec in_second_text(Catalogue.t()) :: [String.t()]
  def in_second_text(catalogues) do
    check_second_form(catalogues, fn locale, message ->
      pattern = usual_form!(locale)

      message
      |> segments()
      |> Enum.any?(fn
        {first, second} -> first != second and second =~ pattern
        _common -> false
      end)
    end)
  end

  @doc "Guest plurals with a marker in some of their forms and none in others."
  @spec partly_marked_plurals(Catalogue.t()) :: [String.t()]
  def partly_marked_plurals(catalogues) do
    check_second_form(catalogues, fn _locale, message ->
      marked?(message) and
        message |> Catalogue.raw_msgstrs() |> Enum.any?(&(&1 != "" and not marked_text?(&1)))
    end)
  end

  @doc """
  Guest translations where a doubled, leading or trailing space is in one of the
  two texts and not in the other, as a space left beside an empty side is.
  """
  @spec uneven_spacing(Catalogue.t()) :: [String.t()]
  def uneven_spacing(catalogues) do
    check_second_form(catalogues, fn _locale, message ->
      message
      |> Catalogue.raw_msgstrs()
      |> Enum.any?(fn msgstr ->
        {first, second} = AddressFormInterpolation.split!(msgstr)
        spacing(first) != spacing(second)
      end)
    end)
  end

  @doc "Guest translations with both a marker and a comment that they need none."
  @spec marked_and_commented(Catalogue.t()) :: [String.t()]
  def marked_and_commented(catalogues) do
    check_second_form(catalogues, fn _locale, message ->
      marked?(message) and (commented?(message, @one_form) or commented?(message, @host_only))
    end)
  end

  @doc "Markers in a language without a second form, or outside the guest domains."
  @spec misplaced(Catalogue.t()) :: [String.t()]
  def misplaced(catalogues) do
    for locale <- Catalogue.locales(catalogues),
        domain <- catalogues.domains,
        not second_form_read?(catalogues, locale, domain),
        message <- Catalogue.messages(catalogues, locale, domain),
        marked?(message),
        do: Catalogue.finding(catalogues, locale, domain, message)
  end

  # Runs `failing?` over the translated messages of every catalogue that must
  # offer a second form. An untranslated one has nothing to mark yet, and the
  # completeness check reports it.
  defp check_second_form(catalogues, failing?) do
    for locale <- Catalogue.locales(catalogues),
        domain <- catalogues.domains,
        second_form_read?(catalogues, locale, domain),
        message <- Catalogue.messages(catalogues, locale, domain),
        Enum.any?(Catalogue.raw_msgstrs(message), &(&1 != "")),
        failing?.(locale, message),
        do: Catalogue.finding(catalogues, locale, domain, message)
  end

  defp second_form_read?(catalogues, locale, domain),
    do: locale in catalogues.address_form_locales and domain in catalogues.guest_domains

  defp marked?(message), do: message |> segments() |> Enum.any?(&is_tuple/1)

  defp marked_text?(msgstr),
    do: msgstr |> AddressFormInterpolation.parse!() |> Enum.any?(&is_tuple/1)

  # The segments of every msgstr of a message, one per plural form.
  defp segments(message) do
    message
    |> Catalogue.raw_msgstrs()
    |> Enum.flat_map(&AddressFormInterpolation.parse!/1)
  end

  defp spacing(text) do
    {String.starts_with?(text, " "), String.ends_with?(text, " "),
     length(Regex.scan(~r/ {2,}/, text))}
  end

  defp commented?(message, comment),
    do: Enum.any?(message.comments, &(String.trim(&1) == comment))

  defp addresses_in_english?(%Message.Singular{msgid: msgid}), do: english_address?(msgid)

  defp addresses_in_english?(%Message.Plural{msgid: msgid, msgid_plural: plural}),
    do: english_address?(msgid) or english_address?(plural)

  defp english_address?(iodata), do: IO.iodata_to_binary(iodata) =~ @english_address

  defp usual_form_outside_markers?(locale, message) do
    pattern = usual_form!(locale)

    message
    |> Catalogue.raw_msgstrs()
    |> Enum.any?(fn msgstr ->
      msgstr
      |> AddressFormInterpolation.parse!()
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" ")
      |> String.match?(pattern)
    end)
  end

  # A language listed without a pattern would pass with its usual form unchecked.
  defp usual_form!(locale) do
    Map.get(@usual_form, locale) ||
      raise ArgumentError,
            "no pattern for #{inspect(locale)}'s usual form of address: it is listed in " <>
              "`config :tymeslot, :address_forms`, so add its words to @usual_form in " <>
              inspect(__MODULE__)
  end

  defp second_form!(locale) do
    case @second_form do
      %{^locale => pattern} ->
        pattern

      _unlisted ->
        raise ArgumentError,
              "no pattern for #{inspect(locale)}'s second form of address: it is listed in " <>
                "`config :tymeslot, :address_forms`, so add its words to @second_form in " <>
                "#{inspect(__MODULE__)}, or nil when none of them means only that"
    end
  end
end
