defmodule Tymeslot.GettextCompletenessCase.AddressForms do
  @moduledoc """
  The form-of-address checks of `Tymeslot.GettextCompletenessCase`, over the
  catalogues `Catalogue.load/3` read: the languages with a second form must
  write it wherever a guest domain addresses the reader, and nothing else may
  carry a marker (`TymeslotWeb.Gettext.AddressFormInterpolation`).

  Each check returns a list of readable findings, as `Catalogue`'s do.
  """

  alias Expo.Message
  alias Tymeslot.GettextCompletenessCase.Catalogue
  alias TymeslotWeb.Gettext.AddressFormInterpolation

  @one_form "one form"
  @english_address ~r/\b(?:you|your|yours|yourself|please)\b/iu
  # The words of each language's usual form, so that a translation which
  # addresses the reader is found even where its English does not. German is
  # matched capitalised: lowercase `sie` is "she" or "they".
  @usual_form %{
    "cs" => ~r/\b(?:vy|vás|vám|vámi|váš|vaš\w*)\b/iu,
    "de" => ~r/\b(?:Sie|Ihnen|Ihr(?:e[nmrs]?)?)\b/u,
    "es" => ~r/\b(?:tú|tu|tus|te|ti)\b/iu,
    "fr" => ~r/\b(?:vous|votre|vos|veuillez)\b/iu,
    "it" => ~r/\b(?:tu|tuo|tua|tuoi|tue|ti)\b/iu,
    "nl" => ~r/\b(?:je|jij|jou|jouw)\b/iu,
    "pl" => ~r/\b(?:ty|twój|twoj\w*|twoi\w*|cię|ci)\b/iu,
    "uk" => ~r/\b(?:ви|вас|вам|вами|ваш\w*)\b/iu
  }

  @doc """
  Guest translations that address the reader, with no marker and no
  `# one form` comment.
  """
  @spec unmarked(Catalogue.t()) :: [String.t()]
  def unmarked(catalogues) do
    check_second_form(catalogues, fn locale, message ->
      not marked?(message) and not one_form?(message) and
        (addresses_in_english?(message) or usual_form_outside_markers?(locale, message))
    end)
  end

  @doc "Marked guest translations with a word of the usual form outside every marker."
  @spec outside_markers(Catalogue.t()) :: [String.t()]
  def outside_markers(catalogues) do
    check_second_form(catalogues, fn locale, message ->
      marked?(message) and usual_form_outside_markers?(locale, message)
    end)
  end

  @doc "Guest translations with both a marker and the `# one form` comment."
  @spec marked_and_one_form(Catalogue.t()) :: [String.t()]
  def marked_and_one_form(catalogues) do
    check_second_form(catalogues, fn _locale, message ->
      marked?(message) and one_form?(message)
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

  defp marked?(message) do
    message
    |> Catalogue.raw_msgstrs()
    |> Enum.any?(fn msgstr ->
      msgstr |> AddressFormInterpolation.parse!() |> Enum.any?(&is_tuple/1)
    end)
  end

  defp one_form?(message), do: Enum.any?(message.comments, &(String.trim(&1) == @one_form))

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
end
