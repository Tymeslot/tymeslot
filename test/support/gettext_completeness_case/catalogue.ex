defmodule Tymeslot.GettextCompletenessCase.Catalogue do
  @moduledoc """
  Reads a `priv/gettext` directory for `Tymeslot.GettextCompletenessCase`.

  Each check returns a list of readable findings, empty when the catalogues are
  sound, so the test that calls it only has to assert on emptiness and explain
  what a finding means.

  Every file is parsed once, by `load/2`, and the checks read the result. Each
  check covers every locale and domain, so parsing inside each one meant reading
  the whole directory once per check; under a busy full suite that is what pushed
  a single check past ExUnit's 60-second test timeout.

  The parsed files live in `:persistent_term`, not in the struct: a `setup_all`
  context is copied into every test process, and tens of megabytes copied into
  each of some sixty tests costs more than the parsing it saves. A persistent term
  is read in place.
  """

  alias Expo.Message
  alias Expo.Messages
  alias Expo.PluralForms
  alias Expo.PO
  alias ExUnit.Assertions
  alias Tymeslot.AddressForm
  alias Tymeslot.Locales
  alias TymeslotWeb.Gettext.AddressFormInterpolation

  @placeholder ~r/%\{(\w+)\}/
  # An ASCII apostrophe between two letters: an elision written with the wrong
  # character. One in markup or a code literal (`href='…'`) has no letter on at
  # least one side.
  @ascii_elision ~r/\p{L}'\p{L}/u
  # Locales whose glossary requires the typographic apostrophe ’ (U+2019). Italian
  # and Ukrainian glossaries keep the ASCII one.
  @typographic_apostrophe_locales ["fr"]
  @key_style ~r/\A[a-z][a-z0-9]*(_[a-z0-9]+)+\z/

  @enforce_keys [:gettext_path, :domains]
  defstruct [
    :gettext_path,
    :domains,
    admin_locales: [],
    booking_only_locales: [],
    guest_domains: [],
    partial_locales: %{},
    address_form_locales: []
  ]

  @type t :: %__MODULE__{
          gettext_path: Path.t(),
          domains: [String.t()],
          admin_locales: [String.t()],
          booking_only_locales: [String.t()],
          guest_domains: [String.t()],
          partial_locales: %{String.t() => [String.t()]},
          address_form_locales: [String.t()]
        }

  @doc """
  Parses every template and every checked locale's catalogue for `domains`,
  in parallel. A file that fails to parse is kept as its error, so the check that
  reads it fails with the reason rather than the whole module failing to set up.

  Options:

    * `:booking_only_domains`: the domains a booking-only locale must translate
      completely. Without it (`nil`, the default) booking-only locales are out of
      scope and only the admin locales are checked; with a list, even an empty one,
      booking-only locales are checked for structure, fuzzy entries and placeholder
      safety in every domain, and for completeness in these domains only.
    * `:partial_locales`: a map from admin locale to the only domains it must
      translate completely, for an admin locale offered on some of the app's surfaces
      and not others. Every other gate applies to it in full. Empty by default.
    * `:admin_locales` and `:booking_only_locales`: the locales to check, read from
      `Tymeslot.Locales` when not given.
    * `:address_form_locales`: the languages with a second form of address, read
      from `Tymeslot.AddressForm` when not given.
  """
  @spec load(Path.t(), [String.t()], keyword()) :: t()
  def load(gettext_path, domains, opts \\ []) do
    guest_domains = Keyword.get(opts, :booking_only_domains)

    admin_locales =
      Keyword.get_lazy(opts, :admin_locales, fn -> Locales.supported_codes(:admin) end)

    booking_only_locales =
      if is_nil(guest_domains) do
        []
      else
        Keyword.get_lazy(opts, :booking_only_locales, fn ->
          Locales.supported_codes(:booking) -- Locales.supported_codes(:admin)
        end)
      end

    catalogues = %__MODULE__{
      gettext_path: gettext_path,
      domains: domains,
      admin_locales: admin_locales,
      booking_only_locales: booking_only_locales,
      guest_domains: guest_domains || [],
      partial_locales: Keyword.get(opts, :partial_locales, %{}),
      address_form_locales:
        Keyword.get_lazy(opts, :address_form_locales, fn ->
          Map.keys(AddressForm.alternatives())
        end)
    }

    pots = Enum.map(domains, &pot_path(gettext_path, &1))

    pos =
      for locale <- locales(catalogues),
          domain <- domains,
          do: po_path(gettext_path, locale, domain)

    files =
      (pots ++ Enum.filter(pos, &File.exists?/1))
      |> Task.async_stream(&{&1, parse(&1)}, ordered: false, timeout: :infinity)
      |> Map.new(fn {:ok, parsed} -> parsed end)

    :persistent_term.put({__MODULE__, gettext_path}, files)
    catalogues
  end

  @doc "Every locale whose catalogues are checked: the admin ones, then the booking-only ones."
  @spec locales(t()) :: [String.t()]
  def locales(catalogues), do: catalogues.admin_locales ++ catalogues.booking_only_locales

  @doc "Locales whose msgstrs must be filled in, everything except the default locale."
  @spec translated_locales(t()) :: [String.t()]
  def translated_locales(catalogues), do: locales(catalogues) -- [Locales.default_locale()]

  @doc """
  Guest and partial-locale domains the caller named that have no `.pot` template, so
  would check nothing.
  """
  @spec unknown_required_domains(t()) :: [String.t()]
  def unknown_required_domains(catalogues) do
    named = catalogues.guest_domains ++ Enum.concat(Map.values(catalogues.partial_locales))
    named |> Enum.uniq() |> Kernel.--(catalogues.domains)
  end

  @doc "Every `{msgctxt, msgid}` in a domain's `.pot` template, sorted."
  @spec template_keys(t(), String.t()) :: [{String.t(), String.t()}]
  def template_keys(catalogues, domain),
    do: keys(catalogues, pot_path(catalogues.gettext_path, domain))

  @doc """
  How a locale's catalogue differs from its template: `{missing, extra}`, each a
  list of formatted message keys.
  """
  @spec template_drift(t(), String.t(), String.t()) :: {[String.t()], [String.t()]}
  def template_drift(catalogues, locale, domain) do
    path = po_path(catalogues.gettext_path, locale, domain)

    if present?(catalogues, locale, domain) do
      template = template_keys(catalogues, domain)
      actual = keys(catalogues, path)

      {format_keys(template -- actual), format_keys(actual -- template)}
    else
      {[], []}
    end
  end

  @spec missing_catalogues(t()) :: [String.t()]
  def missing_catalogues(catalogues) do
    for locale <- locales(catalogues),
        domain <- catalogues.domains,
        not present?(catalogues, locale, domain),
        do: "#{label(catalogues, locale)}/#{domain}.po"
  end

  @spec header_problems(t()) :: [String.t()]
  def header_problems(catalogues) do
    for locale <- locales(catalogues),
        domain <- catalogues.domains,
        present?(catalogues, locale, domain),
        headers = catalogues |> catalogue(locale, domain) |> Map.fetch!(:headers),
        headers = Enum.join(headers),
        header <- ["Language: #{locale}", "Plural-Forms:"],
        not String.contains?(headers, header),
        do: "#{label(catalogues, locale)}/#{domain}.po is missing its `#{header}` header"
  end

  @spec oversized(t(), pos_integer()) :: [String.t()]
  def oversized(catalogues, max_msgids) do
    for domain <- catalogues.domains,
        count = length(template_keys(catalogues, domain)),
        count > max_msgids,
        do: "#{domain}: #{count} messages"
  end

  @spec filled_source_msgstrs(t()) :: [String.t()]
  def filled_source_msgstrs(catalogues) do
    for domain <- catalogues.domains,
        message <- messages(catalogues, Locales.default_locale(), domain),
        Enum.all?(raw_msgstrs(message), &(&1 != "")),
        do: "#{domain}: #{msgid(message)}"
  end

  @spec key_style_msgids(t()) :: [String.t()]
  def key_style_msgids(catalogues) do
    for domain <- catalogues.domains,
        {_msgctxt, msgid} <- template_keys(catalogues, domain),
        msgid =~ @key_style,
        do: "#{domain}: #{msgid}"
  end

  @spec untranslated(t()) :: [String.t()]
  def untranslated(catalogues) do
    for locale <- translated_locales(catalogues),
        domain <- required_domains(catalogues, locale),
        message <- messages(catalogues, locale, domain),
        Enum.any?(msgstrs(message), &(&1 == "")),
        do: finding(catalogues, locale, domain, message)
  end

  @spec fuzzy(t()) :: [String.t()]
  def fuzzy(catalogues) do
    for locale <- locales(catalogues),
        domain <- catalogues.domains,
        message <- messages(catalogues, locale, domain),
        "fuzzy" in List.flatten(message.flags),
        do: finding(catalogues, locale, domain, message)
  end

  @spec placeholder_mismatches(t()) :: [String.t()]
  def placeholder_mismatches(catalogues) do
    for locale <- translated_locales(catalogues),
        domain <- catalogues.domains,
        message <- messages(catalogues, locale, domain),
        {unknown, dropped} = placeholder_mismatch(message),
        unknown != [] or dropped != [],
        do:
          "#{label(catalogues, locale)}/#{domain}: #{msgid(message)} " <>
            "(unknown: #{inspect(unknown)}, dropped: #{inspect(dropped)})"
  end

  @spec plural_count_mismatches(t()) :: [String.t()]
  def plural_count_mismatches(catalogues) do
    for locale <- locales(catalogues),
        domain <- catalogues.domains,
        present?(catalogues, locale, domain),
        catalogue = catalogue(catalogues, locale, domain),
        nplurals = nplurals(catalogue),
        %Message.Plural{msgstr: msgstr} = message <- catalogue.messages,
        map_size(msgstr) != nplurals,
        do:
          "#{label(catalogues, locale)}/#{domain}: #{msgid(message)} " <>
            "has #{map_size(msgstr)}, expected #{nplurals}"
  end

  @spec ascii_apostrophes(t()) :: [String.t()]
  def ascii_apostrophes(catalogues) do
    for locale <- locales(catalogues),
        locale in @typographic_apostrophe_locales,
        domain <- catalogues.domains,
        message <- messages(catalogues, locale, domain),
        Enum.any?(msgstrs(message), &(&1 =~ @ascii_elision)),
        do: finding(catalogues, locale, domain, message)
  end

  @doc "A catalogue's messages, without the header and the obsolete ones."
  @spec messages(t(), String.t(), String.t()) :: [Message.t()]
  def messages(catalogues, locale, domain),
    do: messages_in(catalogues, po_path(catalogues.gettext_path, locale, domain))

  @doc "How a finding names one message of a locale's catalogue."
  @spec finding(t(), String.t(), String.t(), Message.t()) :: String.t()
  def finding(catalogues, locale, domain, message),
    do: "#{label(catalogues, locale)}/#{domain}: #{msgid(message)}"

  @doc "The msgstrs of a message as written, one per plural form."
  @spec raw_msgstrs(Message.t()) :: [String.t()]
  def raw_msgstrs(%Message.Singular{msgstr: msgstr}), do: [text(msgstr)]

  def raw_msgstrs(%Message.Plural{msgstr: msgstr}),
    do: Enum.map(msgstr, fn {_i, str} -> text(str) end)

  @spec format_list([String.t()]) :: String.t()
  def format_list(items) do
    items
    |> Enum.sort()
    |> Enum.map_join("\n", &"      - #{inspect(String.slice(&1, 0, 90))}")
  end

  # A booking-only or partial locale is named as such in every finding, so a reader
  # sees why its other domains are not listed among the gaps.
  defp label(catalogues, locale) do
    cond do
      locale in catalogues.booking_only_locales -> "#{locale} (booking-only)"
      Map.has_key?(catalogues.partial_locales, locale) -> "#{locale} (partial)"
      true -> locale
    end
  end

  # An admin locale must translate every domain; a booking-only one only the guest
  # domains, since no guest reads the rest, and a partial one only the domains the
  # caller named for it.
  defp required_domains(catalogues, locale) do
    cond do
      locale in catalogues.booking_only_locales ->
        Enum.filter(catalogues.domains, &(&1 in catalogues.guest_domains))

      Map.has_key?(catalogues.partial_locales, locale) ->
        Enum.filter(catalogues.domains, &(&1 in Map.fetch!(catalogues.partial_locales, locale)))

      true ->
        catalogues.domains
    end
  end

  defp po_path(gettext_path, locale, domain),
    do: Path.join([gettext_path, locale, "LC_MESSAGES", "#{domain}.po"])

  defp pot_path(gettext_path, domain), do: Path.join(gettext_path, "#{domain}.pot")

  defp parse(path) do
    case PO.parse_file(path) do
      {:ok, messages} ->
        {:ok, messages}

      {:error, reason} when is_atom(reason) ->
        {:error, reason |> :file.format_error() |> to_string()}

      {:error, error} ->
        {:error, Exception.message(error)}
    end
  end

  defp present?(catalogues, locale, domain),
    do: Map.has_key?(files(catalogues), po_path(catalogues.gettext_path, locale, domain))

  defp files(catalogues), do: :persistent_term.get({__MODULE__, catalogues.gettext_path})

  defp parsed!(catalogues, path) do
    case Map.fetch(files(catalogues), path) do
      {:ok, {:ok, messages}} -> messages
      {:ok, {:error, reason}} -> Assertions.flunk("#{path} is not a valid .po file: #{reason}")
      # An absent file has nothing to check; `missing_catalogues/1` names it once,
      # instead of every other check crashing on it.
      :error -> %Messages{messages: []}
    end
  end

  defp catalogue(catalogues, locale, domain),
    do: parsed!(catalogues, po_path(catalogues.gettext_path, locale, domain))

  defp messages_in(catalogues, path) do
    catalogues
    |> parsed!(path)
    |> Map.fetch!(:messages)
    |> Enum.reject(&(&1.obsolete or msgid(&1) == ""))
  end

  # A message is identified by its context as well as its msgid: the same msgid
  # under two contexts is two messages.
  defp keys(catalogues, path) do
    catalogues |> messages_in(path) |> Enum.map(&{text(&1.msgctxt), msgid(&1)}) |> Enum.sort()
  end

  defp format_keys(keys) do
    Enum.map(keys, fn
      {"", msgid} -> msgid
      {msgctxt, msgid} -> "[#{msgctxt}] #{msgid}"
    end)
  end

  defp msgid(message), do: text(message.msgid)

  # Every text a reader can be shown: both forms of each msgstr.
  defp msgstrs(message) do
    message
    |> raw_msgstrs()
    |> Enum.flat_map(fn msgstr ->
      {first, second} = AddressFormInterpolation.split!(msgstr)
      Enum.uniq([first, second])
    end)
  end

  # Returns `{unknown, dropped}`. An empty msgstr is a gap, which the completeness
  # check reports where it matters, so it has no placeholders to get wrong here (a
  # booking-only locale leaves its host-only domains empty). A plural form
  # legitimately omits placeholders (a singular often spells out the count), so only
  # unknown ones count there.
  defp placeholder_mismatch(%Message.Singular{msgid: msgid, msgstr: msgstr} = message) do
    if text(msgstr) == "" do
      {[], []}
    else
      expected = placeholders(msgid)
      actual = message |> msgstrs() |> Enum.map(&placeholders/1)

      {actual |> Enum.flat_map(&(&1 -- expected)) |> Enum.uniq(),
       actual |> Enum.flat_map(&(expected -- &1)) |> Enum.uniq()}
    end
  end

  defp placeholder_mismatch(%Message.Plural{} = message) do
    allowed = ["count" | placeholders(message.msgid) ++ placeholders(message.msgid_plural)]

    unknown =
      message
      |> msgstrs()
      |> Enum.flat_map(&placeholders/1)
      |> Enum.uniq()
      |> Kernel.--(allowed)

    {unknown, []}
  end

  # This runs over every message in every locale, so skip the regex for the
  # majority of strings that hold no placeholder at all.
  defp placeholders(iodata) do
    string = text(iodata)

    if String.contains?(string, "%{") do
      @placeholder
      |> Regex.scan(string, capture: :all_but_first)
      |> List.flatten()
      |> Enum.uniq()
    else
      []
    end
  end

  defp nplurals(%Messages{} = catalogue) do
    {:ok, %PluralForms{nplurals: nplurals}} =
      catalogue |> Messages.get_header("Plural-Forms") |> Enum.join() |> PluralForms.parse()

    nplurals
  end

  defp text(nil), do: ""
  defp text(iodata), do: IO.iodata_to_binary(iodata)
end
