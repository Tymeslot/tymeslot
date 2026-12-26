defmodule Tymeslot.Integrations.Shared.StoredReason do
  @moduledoc """
  Translates the reason stored on an integration's `sync_error`.

  The flagging callers (Oban workers, `ReauthHandling`, the video providers)
  persist the reason as its untranslated English msgid, marked with
  `dgettext_noop/2` in one of `domains/0`. Translating at write time would
  bake in the locale of whichever process raised the flag, which is not the
  owner's. Looking the msgid up when it is shown, in the reader's locale, is
  the one place it is translated, for the dashboard card and the reconnect
  email alike; a reason that isn't a known msgid in any of them (a raw
  diagnostic string, or a row flagged before reasons were stored this way)
  comes back unchanged.

  A reason that names something only known when it was recorded (the
  mailbox or the calendar that refused a read, the meeting types that book
  into it, an event that could not be read) is stored with its bindings after the msgid (`with_bindings/2`),
  in the same column, so whatever clears or replaces `sync_error` clears or
  replaces them too. A plain msgid carries none and
  reads exactly as before.
  """

  alias Gettext.Interpolation.Default, as: Interpolation

  @domains ~w[integrations_calendar integrations_video dashboard_calendar_providers
              dashboard_integrations dashboard_video]

  # Between a msgid and its bindings: a control character no msgid contains,
  # and one PostgreSQL stores (a null byte it refuses).
  @separator "\u001F"

  # The bindings a stored reason may carry. Gettext interpolates atom keys,
  # so reading them back maps each stored name to one of these rather than
  # creating atoms from the database.
  @binding_keys [:address, :calendar, :event, :meeting_types]
  @binding_names Map.new(@binding_keys, &{Atom.to_string(&1), &1})

  @doc "The gettext domains a stored reason is looked up in, as a msgid."
  @spec domains() :: [String.t()]
  def domains, do: @domains

  @doc """
  `msgid` stored with `bindings` for its placeholders. Only the keys
  `#{inspect(@binding_keys)}` are accepted; any other raises.
  """
  @spec with_bindings(String.t(), keyword(String.t())) :: String.t()
  def with_bindings(msgid, bindings) do
    bindings = Keyword.validate!(bindings, @binding_keys)
    msgid <> @separator <> URI.encode_query(bindings)
  end

  @doc "The msgid of a stored reason, without the bindings it may carry."
  @spec msgid(String.t()) :: String.t()
  def msgid(reason), do: reason |> decode() |> elem(0)

  @doc """
  `reason` translated into the current locale from the first of `domains/0`
  that has it, with its bindings interpolated, or returned as stored (its
  bindings interpolated into the English) when none does.
  """
  @spec translate(String.t()) :: String.t()
  def translate(reason) do
    {msgid, bindings} = decode(reason)
    untranslated = interpolate(msgid, bindings)

    Enum.find_value(@domains, untranslated, fn domain ->
      case Gettext.dgettext(TymeslotWeb.Gettext, domain, msgid, bindings) do
        ^untranslated -> nil
        translated -> translated
      end
    end)
  end

  defp decode(reason) do
    case String.split(reason, @separator, parts: 2) do
      [msgid, query] -> {msgid, decode_bindings(query)}
      [msgid] -> {msgid, %{}}
    end
  end

  defp decode_bindings(query) do
    for {name, value} <- URI.decode_query(query),
        Map.has_key?(@binding_names, name),
        into: %{},
        do: {Map.fetch!(@binding_names, name), value}
  end

  defp interpolate(msgid, bindings) when map_size(bindings) == 0, do: msgid

  defp interpolate(msgid, bindings) do
    case Interpolation.runtime_interpolate(msgid, bindings) do
      {:ok, interpolated} -> interpolated
      {:missing_bindings, partial, _missing} -> partial
    end
  end
end
