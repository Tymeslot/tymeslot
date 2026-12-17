defmodule Tymeslot.Locales do
  @moduledoc """
  Shared locale utilities for the core domain layer.

  Provides access to locale configuration without coupling domain modules
  to the web layer's LocaleHandler.

  Locales come in two tiers. The `supported:` locales are full interface
  languages; the `booking_only:` ones are offered on public booking pages and
  in guest-facing mail only, never as the language of the dashboard, account,
  admin or onboarding. Every list and acceptance function therefore names the
  surface whose reader it serves: `:admin` for a signed-in user reading their
  own interface, `:booking` for a guest.
  """

  alias Tymeslot.AppEnv

  # The development-only pseudo-localisation locale. It is deliberately absent
  # from both locale lists so it never appears in a language picker; it is
  # only ever *accepted* by the locale resolver when `pseudo_enabled?/0` is true
  # (dev). See `TymeslotWeb.Gettext.Pseudo`.
  @pseudo_code "pseudo"

  # Generous for any real language tag (BCP 47 tags in the wild stay well
  # under this); anything longer is refused before it is normalised.
  @max_tag_length 35

  @type surface :: :admin | :booking
  @type locale :: %{code: String.t(), name: String.t(), country_code: atom()}

  @doc """
  Returns the configured default locale code, falling back to "en".

  This is the instance-wide default: the source language translations are
  written against, and the locale the URL structure treats as unprefixed. Use
  `admin_default_locale/0` or `booking_default_locale/0` at request- and
  recipient-facing resolution points instead, so an admin can set a fallback
  per surface without moving the structural default.
  """
  @spec default_locale() :: String.t()
  def default_locale do
    AppEnv.get_env(:tymeslot, :locales, [])[:default] || "en"
  end

  @doc """
  The locale the authenticated app falls back to: dashboard, account,
  onboarding, admin, and the account mail addressed to a registered user.

  Only the *fallback*: detection still wins. A signed-in user's saved
  language, a locale-prefixed path, and the browser's `Accept-Language` all
  outrank this; it is what resolves when none of them yield a supported
  locale. Unset (the default), or set to a code that is not an admin locale,
  means the instance-wide `default_locale/0`.
  """
  @spec admin_default_locale() :: String.t()
  def admin_default_locale, do: surface_default(:admin_default_locale)

  @doc """
  The locale public booking pages fall back to, along with the booking mail and
  calendar invites addressed to an attendee whose language is unknown.

  Only the *fallback*: a visitor's `Accept-Language` and an explicit
  `?locale=` still win. It may be a booking-only locale. Unset (the default)
  means the instance-wide `default_locale/0`.
  """
  @spec booking_default_locale() :: String.t()
  def booking_default_locale, do: surface_default(:booking_default_locale)

  # A surface default is admin-editable (`Tymeslot.AppSettings` projects the DB
  # override onto this key), so it can outlive the locale it names: dropping a
  # language from the config leaves any install that had selected it holding a
  # code nothing can render. Validate on read, against the surface the default
  # serves, rather than trusting the stored value, so a stale override (or a
  # booking-only code stored as the admin default) degrades to the instance
  # default instead of rendering untranslated msgids.
  defp surface_default(key) do
    case AppEnv.get_env(:tymeslot, key) do
      code when is_binary(code) ->
        if acceptable?(code, surface_for_setting(key)), do: code, else: default_locale()

      _unset ->
        default_locale()
    end
  end

  @doc """
  The surface an admin-editable default-locale setting is the fallback for,
  and so the tier its value must come from: the admin default is an
  interface language, the booking default may be any booking locale.
  """
  @spec surface_for_setting(:admin_default_locale | :booking_default_locale) :: surface()
  def surface_for_setting(:admin_default_locale), do: :admin
  def surface_for_setting(:booking_default_locale), do: :booking

  @doc """
  The fallback that ends locale resolution on `surface`:
  `admin_default_locale/0` or `booking_default_locale/0`.
  """
  @spec default_locale_for(surface()) :: String.t()
  def default_locale_for(:admin), do: admin_default_locale()
  def default_locale_for(:booking), do: booking_default_locale()

  @doc """
  Whether the development pseudo-localisation locale is enabled.

  Off everywhere except dev (see `config/dev.exs`); guarantees the pseudo locale
  can never render in production regardless of request input.
  """
  @spec pseudo_enabled?() :: boolean()
  def pseudo_enabled?,
    do: AppEnv.get_env(:tymeslot, :pseudo_locale_enabled, false) == true

  @doc """
  Whether `code` is the pseudo locale and pseudo-localisation is enabled, so
  that it may be applied on any surface. For a page that narrows the locale
  lists further, so it can keep the pseudo locale the lists never contain.
  """
  @spec pseudo?(term()) :: boolean()
  def pseudo?(code), do: code == @pseudo_code and pseudo_enabled?()

  @doc """
  Whether `code` may be applied as the request locale on `surface`.

  A code is acceptable when it is in `supported_codes(surface)`, or when it is
  the pseudo locale *and* pseudo-localisation is enabled (on either surface).
  Use this at locale-resolution boundaries instead of a bare
  `code in supported_codes(surface)` so the pseudo locale is honoured in dev
  without leaking into user-facing language pickers.
  """
  @spec acceptable?(term(), surface()) :: boolean()
  def acceptable?(code, surface), do: acceptable_in?(code, codes(surface), pseudo_enabled?())

  defp acceptable_in?(code, codes, pseudo?) when is_binary(code),
    do: code in codes or (pseudo? and code == @pseudo_code)

  defp acceptable_in?(_code, _codes, _pseudo?), do: false

  @doc """
  Whether `code` is a registered locale on either surface, whatever the
  surface. Used to decide whether a regional request tag (`pt-PT`) names a
  locale of its own or only its language (`de-AT` reduces to `de`).
  """
  @spec registered?(term()) :: boolean()
  def registered?(code), do: acceptable_in?(code, codes(:booking), false)

  @doc """
  The BCP 47 language tag for a locale code, for anywhere the code leaves
  Elixir: the HTML `lang` attribute, JavaScript's `Intl`, embed snippets, ICS
  files. A regional code is written with an underscore for Gettext (`"pt_PT"`)
  but as `"pt-PT"` in a language tag, and `Intl` rejects the underscore form
  outright. A bare language code is already a valid tag.

      iex> Tymeslot.Locales.bcp47("pt_PT")
      "pt-PT"

      iex> Tymeslot.Locales.bcp47("de")
      "de"
  """
  @spec bcp47(String.t()) :: String.t()
  def bcp47(code) when is_binary(code), do: String.replace(code, "_", "-")

  @doc """
  The locale code a language tag names, the reverse of `bcp47/1`, for a tag
  read from a request (`?locale=`, `Accept-Language`) or a stored setting.

  Trims and lowercases, then reduces a language-region tag to its language
  (`de-AT` and `DE_at` both become `"de"`), unless the pair is itself a
  registered locale (`pt-PT` and `pt_pt` both become `"pt_PT"`). Returns
  `nil` for anything other than a valid string of a plausible tag's length.
  Not a validator: `acceptable/2` or `resolve/3` whitelists the result.

      iex> Tymeslot.Locales.normalize("pt-PT")
      "pt_PT"

      iex> Tymeslot.Locales.normalize("de-AT")
      "de"
  """
  @spec normalize(term()) :: String.t() | nil
  def normalize(tag) when is_binary(tag) and byte_size(tag) <= @max_tag_length do
    if String.valid?(tag) do
      tag
      |> String.trim()
      |> String.downcase()
      |> String.split(["-", "_"], parts: 2)
      |> language_or_registered_region()
    end
  end

  def normalize(_tag), do: nil

  defp language_or_registered_region([language]), do: language

  defp language_or_registered_region([language, region]) do
    regional = language <> "_" <> String.upcase(region)
    if registered?(regional), do: regional, else: language
  end

  @doc """
  Returns `code` unchanged when it is acceptable on `surface` (see
  `acceptable?/2`), or `nil` otherwise.
  """
  @spec acceptable(term(), surface()) :: String.t() | nil
  def acceptable(code, surface) do
    if acceptable?(code, surface), do: code
  end

  @doc """
  The language to write to a guest the host invites directly, from the host's
  own language.

  A booking page resolves its visitor's language from the request; a meeting
  the host creates from the dashboard has no visitor to ask, so the host's own
  language stands in: the one they chose (`users.locale`), else the one their
  browser last asked for (`users.detected_locale`). A host with neither falls
  back to the language public booking pages use rather than the dashboard's
  fallback: the reader here is a guest, not an admin.

  Only the *default* a form offers. Which language a given guest was actually
  written to is stored on the meeting.
  """
  @spec guest_default_locale(map() | nil) :: String.t()
  def guest_default_locale(%{} = user) do
    resolve(
      [Map.get(user, :locale), Map.get(user, :detected_locale)],
      booking_default_locale(),
      :booking
    )
  end

  def guest_default_locale(_user), do: booking_default_locale()

  @doc """
  Resolves a locale for `surface` from `candidates`, highest priority first:
  the first one acceptable there (see `acceptable?/2`) wins, otherwise
  `fallback`.

  This is the one precedence rule every resolution point shares (the HTTP
  `LocalePlug` and the LiveView locale hooks), so they cannot drift apart.
  Each candidate is validated on its own: an unacceptable one (a stale,
  unsupported user preference, an invalid `?locale=` param, a booking-only
  code on the admin surface, `nil` for an absent source) falls through to the
  next instead of short-circuiting the chain and discarding a perfectly valid
  lower-priority source. `fallback` is returned as given, so pass the matching
  surface default, which is validated already.

      iex> Tymeslot.Locales.resolve([nil, "xx", "de", "fr"], "en", :admin)
      "de"

      iex> Tymeslot.Locales.resolve([nil, "xx"], "en", :booking)
      "en"
  """
  @spec resolve([term()], String.t(), surface()) :: String.t()
  def resolve(candidates, fallback, surface) when is_list(candidates) and is_binary(fallback) do
    # Read the config once for the whole chain rather than once per candidate.
    codes = codes(surface)
    pseudo? = pseudo_enabled?()
    Enum.find(candidates, fallback, &acceptable_in?(&1, codes, pseudo?))
  end

  @doc """
  The locales offered on `surface`, each a `%{code:, name:, country_code:}`
  map.

    * `:admin`: the interface languages, the `supported:` list in its
      configured order. Dashboard, account, admin and onboarding pickers list
      these, and `users.locale` holds one of them.
    * `:booking`: the admin locales plus the `booking_only:` ones, sorted by
      name with diacritics stripped and case ignored, so a booking-only
      language takes its alphabetical place in the booking page switcher and
      in the dashboard's booking-content pickers.

  The pseudo locale is never in either list. Returns an empty list if the
  configuration key is absent.
  """
  @spec supported(surface()) :: [locale()]
  def supported(:admin), do: admin_entries(config())

  def supported(:booking) do
    config = config()

    case booking_only_entries(config) do
      [] -> admin_entries(config)
      entries -> Enum.sort_by(admin_entries(config) ++ entries, &sort_key(&1.name))
    end
  end

  @doc """
  The codes of `supported(surface)`, in the same order.
  """
  @spec supported_codes(surface()) :: [String.t()]
  def supported_codes(surface) do
    Enum.map(supported(surface), & &1.code)
  end

  @doc """
  Whether `code` is a booking-only locale: offered on booking pages and in
  guest-facing mail, never as an interface language.
  """
  @spec booking_only?(String.t()) :: boolean()
  def booking_only?(code) when is_binary(code), do: code in booking_only_codes()
  def booking_only?(_code), do: false

  @doc """
  Checks the `booking_only:` config, raising `ArgumentError` on an entry that
  lacks a string `:code`, a string `:name` or an atom `:country_code`, on a
  code also listed under `supported:`, and on a booking-only `default:`.

  Run once at boot (`Tymeslot.Application`), so a misconfigured install
  refuses to start rather than failing on booking pages: such an entry would
  otherwise be a locale listed but never told apart from an interface
  language, or an instance default the admin surface cannot render.
  """
  @spec validate_config!() :: :ok
  def validate_config! do
    Enum.each(booking_only_entries(config()), &validate_booking_only!/1)
  end

  # Membership only, so acceptance skips the name sort `supported/1` does.
  defp codes(:admin), do: supported_codes(:admin)

  defp codes(:booking) do
    config = config()
    Enum.map(admin_entries(config) ++ booking_only_entries(config), & &1.code)
  end

  # Read at runtime, like the rest of the locale config, so tests can override
  # it; `validate_config!/0` has checked the `booking_only:` entries' shape.
  # Each public function reads it once: the read copies the whole list.
  defp config, do: AppEnv.get_env(:tymeslot, :locales, [])

  defp admin_entries(config), do: Keyword.get(config, :supported, [])
  defp booking_only_entries(config), do: Keyword.get(config, :booking_only, [])

  defp booking_only_codes, do: Enum.map(booking_only_entries(config()), & &1.code)

  defp validate_booking_only!(%{code: code, name: name, country_code: country_code} = entry)
       when is_binary(code) and is_binary(name) and is_atom(country_code) do
    cond do
      code in supported_codes(:admin) ->
        raise ArgumentError,
              "config :tymeslot, :locales lists #{inspect(code)} under both supported: and " <>
                "booking_only:; a locale belongs to exactly one tier"

      code == default_locale() ->
        raise ArgumentError,
              "config :tymeslot, :locales has default: #{inspect(code)}, a booking-only " <>
                "locale; the instance default must be listed under supported:"

      true ->
        entry
    end
  end

  defp validate_booking_only!(entry) do
    raise ArgumentError,
          "config :tymeslot, :locales has a booking_only: entry without a string :code, " <>
            "a string :name and an atom :country_code: #{inspect(entry)}"
  end

  # "Čeština" sorts as "cestina": decompose, drop the combining diacritical
  # marks (U+0300 to U+036F), ignore case.
  defp sort_key(name) do
    name
    |> :unicode.characters_to_nfd_binary()
    |> strip_combining_marks()
    |> String.downcase()
  end

  defp strip_combining_marks(nfd),
    do: for(<<c::utf8 <- nfd>>, c not in 0x300..0x36F, into: "", do: <<c::utf8>>)
end
