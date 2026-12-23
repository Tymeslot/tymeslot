defmodule Tymeslot.MeetingTypes.RedirectUrl do
  @moduledoc """
  The address a meeting type sends its bookers to once a new booking is made
  (`redirect_url`), kept apart from `Tymeslot.MeetingTypes.MeetingTypeSchema`
  like its other rules (`Tymeslot.MeetingTypes.EmailVerificationRule`).

  Blank means "stay on Tymeslot's own confirmation" and is stored as NULL, so
  a host clearing the field turns the redirect off rather than storing an
  empty address the booking page would have to tell apart from none.

  Anything else must be an absolute `http` or `https` address with a host:
  the booking page hands it to the browser as a top-level navigation
  (`Phoenix.LiveView.redirect/2` with `external:`), and to the embedding
  page's script, so a relative path, a `javascript:` or `data:` URL, or a
  host-less `https:///path` must never get that far. 2048 characters is the
  longest address every browser still navigates to reliably, and leaves
  room for the booking details `Tymeslot.Bookings.RedirectParams` appends.

  An address is stored in the form a browser sends: trimmed, its scheme in
  lower case, an internationalised host in punycode and any other non-ASCII
  character percent-encoded, so `https://münchen.de/für` works as typed.

  `check/1` is the one rule, so the form's instant feedback and the
  changeset cannot disagree. Its errors are `{msgid, opts}` pairs of the
  `errors` domain, the shape `Ecto.Changeset.add_error/4` stores and
  `TymeslotWeb.Components.CoreComponents.Forms.translate_error/1` reads.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Ecto.Changeset, only: [add_error: 4, fetch_change: 2, put_change: 3]

  alias Tymeslot.Utils.UriUtils

  @max_length 2048
  @schemes ~w(http https)

  @typedoc "An error as a changeset stores it: an `errors`-domain msgid and its bindings."
  @type error :: {String.t(), keyword()}

  @doc "The longest address accepted, in characters."
  @spec max_length() :: pos_integer()
  def max_length, do: @max_length

  @doc """
  The address to store for `value`: `{:ok, nil}` for a blank one (nothing to
  redirect to), `{:ok, url}` in its stored form for a valid one, `{:error,
  error}` otherwise. Checking a stored address returns it unchanged.
  """
  @spec check(term()) :: {:ok, String.t() | nil} | {:error, error()}
  def check(nil), do: {:ok, nil}

  def check(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:ok, nil}
      url -> url |> normalise() |> check_url()
    end
  end

  def check(_value), do: {:error, invalid()}

  @doc """
  Checks a changed `redirect_url` and stores what `check/1` returns, or adds
  its error. Only a change is checked, so a changeset that does not touch the
  field (toggling `is_active`, say) never fails on it.
  """
  @spec validate_changeset(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  def validate_changeset(changeset) do
    with {:ok, value} <- fetch_change(changeset, :redirect_url),
         {:ok, url} <- check(value) do
      put_change(changeset, :redirect_url, url)
    else
      :error -> changeset
      {:error, {message, opts}} -> add_error(changeset, :redirect_url, message, opts)
    end
  end

  # What a browser does to an address typed into it. The scheme matters most:
  # `Phoenix.LiveView.redirect/2` raises on one that is not lower-case.
  # Anything that is not an http(s) address is left for `check_url/1`.
  defp normalise(url) do
    case Regex.run(~r{\A(https?)://([^/?#]*)(.*)\z}is, url, capture: :all_but_first) do
      [scheme, authority, rest] ->
        String.downcase(scheme) <>
          "://" <> ascii_authority(authority) <> URI.encode(rest, &ascii?/1)

      nil ->
        url
    end
  end

  # A host with no ASCII form is left as typed, which `URI.new/1` refuses.
  defp ascii_authority(authority) do
    [host | port] = String.split(authority, ":", parts: 2)

    with false <- ascii_only?(host),
         {:ok, ascii} <- UriUtils.punycode(host) do
      Enum.join([ascii | port], ":")
    else
      _ascii_or_refused -> authority
    end
  end

  defp ascii_only?(string), do: string |> :binary.bin_to_list() |> Enum.all?(&ascii?/1)

  defp ascii?(byte), do: byte < 128

  defp check_url(url) do
    cond do
      String.length(url) > @max_length ->
        {:error,
         {"should be at most %{count} character(s)",
          count: @max_length, validation: :length, kind: :max, type: :string}}

      absolute_web_address?(url) ->
        {:ok, url}

      true ->
        {:error, invalid()}
    end
  end

  # `URI.new/1` refuses whitespace and other characters a browser would have
  # to guess about.
  defp absolute_web_address?(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}} when scheme in @schemes and is_binary(host) ->
        host != ""

      _other ->
        false
    end
  end

  defp invalid,
    do:
      {dgettext_noop("errors", "must be a full web address starting with http:// or https://"),
       validation: :format}
end
