defmodule Tymeslot.ContentTranslations.Languages do
  @moduledoc """
  The booking languages of an organiser, one account-wide setting on the
  profile shared by every booking page:

    * the **original** language, the one their texts are written in
      (`content_locale`, `original/1`), always offered;
    * the **translation** languages (`translation_locales`), the only ones
      their texts are translated into;
    * whether the booking page is offered in **every** interface language
      (`offer_all_locales`, the default) as well as the original and the
      translation languages, or only in those two.

  A booking-only language (`Tymeslot.Locales.booking_only?/1`) is never
  offered by `offer_all_locales` alone: the organiser adds it as a
  translation language, or writes their texts in it.

  Accepts a profile struct or a plain map (a demo persona, which carries none
  of these fields and so offers every interface language, its texts in the
  fallback language).
  """

  alias Tymeslot.Locales

  @doc """
  The language the organiser's texts are written in: `content_locale`, which
  saving the booking languages always sets
  (`Tymeslot.Profiles.update_booking_languages/2`).

  Unset, it is the booking pages' fallback, which an admin can change. A
  fallback since moved onto one of the organiser's translation languages
  cannot be their original (those texts are translations, and stay shown),
  so the first supported language they do not translate into stands in.
  """
  @spec original(map() | nil) :: String.t()
  def original(profile) do
    case profile && Map.get(profile, :content_locale) do
      code when is_binary(code) ->
        if Locales.acceptable?(code, :booking), do: code, else: fallback(profile)

      _unset ->
        fallback(profile)
    end
  end

  @doc """
  The supported languages the organiser translates into, in their order. A
  code no longer supported is left out.
  """
  @spec translation_locales(map() | nil) :: [String.t()]
  def translation_locales(profile), do: chosen(profile) -- [original(profile)]

  @doc """
  The supported languages the organiser has ticked, as stored, which may
  include the original: making a ticked language the original keeps it in
  the list, so making another one the original again ticks it as before.
  Change the list from this, not from `translation_locales/1`.
  """
  @spec chosen(map() | nil) :: [String.t()]
  def chosen(profile) do
    supported = Locales.supported_codes(:booking)

    codes = (profile && Map.get(profile, :translation_locales)) || []
    Enum.filter(codes, &(&1 in supported))
  end

  @doc "Whether the booking page is offered only in the organiser's own languages."
  @spec restricted?(map() | nil) :: boolean()
  def restricted?(profile), do: (profile && Map.get(profile, :offer_all_locales)) == false

  @doc """
  The languages the booking page is offered in: when `restricted?/1`, the
  original followed by the translation languages; otherwise every supported
  language that is an interface language or one of those two, in the order
  of `Locales.supported_codes(:booking)`.
  """
  @spec offered(map() | nil) :: [String.t()]
  def offered(profile) do
    own = own(profile)

    if restricted?(profile) do
      own
    else
      interface = Locales.supported_codes(:admin)
      Enum.filter(Locales.supported_codes(:booking), &(&1 in interface or &1 in own))
    end
  end

  @doc """
  The languages the organiser can translate into: every language the booking
  page is offered in except the original.
  """
  @spec translatable(map() | nil) :: [String.t()]
  def translatable(profile), do: offered(profile) -- [original(profile)]

  @doc """
  Whether the booking page may be shown in `locale`: an acceptable booking
  language the organiser offers (`offered/1`). Offering every interface
  language, they also offer whatever else is acceptable but not
  booking-only, such as the pseudo locale where it is enabled.
  """
  @spec offers?(map() | nil, term()) :: boolean()
  def offers?(profile, locale) do
    Locales.acceptable?(locale, :booking) and
      ((not restricted?(profile) and not Locales.booking_only?(locale)) or
         locale in offered(profile))
  end

  @doc """
  The page language for a visitor: the first of `candidates` (highest
  priority first) that is acceptable and offered, else the original.
  """
  @spec resolve(map() | nil, [term()]) :: String.t()
  def resolve(profile, candidates) when is_list(candidates),
    do: Enum.find(candidates, original(profile), &offers?(profile, &1))

  @typedoc """
  What a visitor's language may come from, highest priority first:

    * `:picked` - the language the visitor chose on this page, the URL's
      `?locale=`;
    * `:remembered` - the language switcher's choice remembered in the
      session, shared by every organiser's pages;
    * `:booked` - the language a meeting was booked in
      (`attendee_locale`), on that meeting's own pages;
    * `:browser` - the browser's `Accept-Language` tags, highest weight
      first.
  """
  @type preferences :: [picked: term(), remembered: term(), booked: term(), browser: [term()]]

  @doc """
  The page language for a visitor, among the languages the organiser offers
  (`offered/1`): the visitor's own pick, else their remembered choice, else
  the language their meeting was booked in, else the first browser language
  offered, else the original.

  A pick the organiser does not offer is not passed over for the next
  candidate: the visitor gets the original, the page's default language, and
  `stale_pick?/2` tells the caller so, to replace the URL's choice. So does a
  remembered interface language the organiser does not offer (one remembered
  from before they restricted their languages, or from another organiser's
  page). A remembered booking-only language is the exception: an organiser
  offers one only once they add it, so on another organiser's page it says
  nothing about what the visitor reads there, and the candidates below it
  decide.
  """
  @spec visitor_locale(map() | nil, preferences()) :: String.t()
  def visitor_locale(profile, preferences) do
    picked = Keyword.get(preferences, :picked)
    remembered = Keyword.get(preferences, :remembered)

    cond do
      offers?(profile, picked) ->
        picked

      Locales.acceptable?(picked, :booking) ->
        original(profile)

      offers?(profile, remembered) ->
        remembered

      Locales.acceptable?(remembered, :booking) and not Locales.booking_only?(remembered) ->
        original(profile)

      true ->
        resolve(profile, [
          Keyword.get(preferences, :booked) | Keyword.get(preferences, :browser, [])
        ])
    end
  end

  @doc """
  Whether `picked`, the visitor's own choice of language, is one the
  booking page cannot be shown in, so `visitor_locale/2` set it aside for the
  original.
  """
  @spec stale_pick?(map() | nil, term()) :: boolean()
  def stale_pick?(profile, picked),
    do: Locales.acceptable?(picked, :booking) and not offers?(profile, picked)

  @doc """
  The language the organiser's texts are shown in on a page in `locale`:
  `locale` when it is one of their translation languages, else nil (the
  original). A language removed from the translations keeps its stored
  texts, but they are no longer shown.
  """
  @spec content_locale(map() | nil, String.t() | nil) :: String.t() | nil
  def content_locale(profile, locale) do
    if is_binary(locale) and locale != original(profile) and
         locale in translation_locales(profile),
       do: locale
  end

  defp own(profile), do: Enum.uniq([original(profile) | translation_locales(profile)])

  defp fallback(profile) do
    translations = chosen(profile)

    Enum.find(
      [
        Locales.booking_default_locale(),
        Locales.default_locale() | Locales.supported_codes(:booking)
      ],
      Locales.booking_default_locale(),
      &(&1 not in translations)
    )
  end
end
