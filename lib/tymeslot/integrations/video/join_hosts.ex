defmodule Tymeslot.Integrations.Video.JoinHosts do
  @moduledoc """
  Where a video join link leads: the host a browser opens, and whether that
  host belongs to a well-known meeting service.

  The host is read the way a browser reads it (the WHATWG URL rules), not the
  way `URI.parse/1` does, because the two disagree on links built to deceive.
  `https://evil.example\\@zoom.us/` is a link to `evil.example` in a browser,
  which treats the backslash as the end of the authority, while `URI.parse/1`
  takes everything before the `@` as userinfo and answers `zoom.us`. So the
  authority ends at the first `/`, `\\`, `?` or `#`, any userinfo runs up to
  its last `@`, and tabs and newlines, which a browser drops, are dropped
  first.

  An internationalised host is given as the punycode (`xn--`) name a browser
  looks up, after the same UTS #46 mapping: full-width letters fold to ASCII,
  and the ideographic and full-width full stops (`。` `．` `｡`) separate labels
  as `.` does. A name written with lookalike letters, such as a Cyrillic `о`
  in `zооm.us`, therefore reads as `xn--zm-fmca.us` and cannot pass for the
  name it imitates. A host that mapping refuses, which no browser opens
  either, is shown percent-encoded for the same reason.

  A known service is matched on its registered domain or any subdomain of it,
  never on a substring: `zoom.us` and `acme.zoom.us` are Zoom,
  `zoom.us.example.org` is not. Only a plain ASCII host, with no userinfo and
  at most a numeric port, can be known; anything else (an internationalised
  name, a percent-encoded or templated host, a credential in the link) is
  unknown, which is the safe answer for a link someone else will click.
  """

  # Each service with the domains its meeting links are served from. A domain
  # here vouches for every subdomain of it, so only list one whose subdomains
  # are all the service's own (a customer's vanity subdomain is fine; a
  # domain where anyone can host arbitrary pages is not).
  @services [
    {"Zoom", ["zoom.us", "zoom.com", "zoomgov.com"]},
    {"Google Meet", ["meet.google.com"]},
    {"Microsoft Teams", ["teams.microsoft.com", "teams.live.com"]},
    {"Webex", ["webex.com"]},
    {"Whereby", ["whereby.com"]},
    {"Jitsi Meet", ["meet.jit.si", "8x8.vc"]},
    {"GoTo Meeting", ["gotomeeting.com", "meet.goto.com"]},
    {"Amazon Chime", ["chime.aws"]},
    {"kMeet", ["kmeet.infomaniak.com"]},
    {"MiroTalk", ["mirotalk.com"]},
    {"FaceTime", ["facetime.apple.com"]}
  ]

  @plain_authority ~r/\A(?<host>[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?)\.?(?::\d*)?\z/

  # What an encoded name may contain to be shown as it is.
  @ascii_host ~r/\A[a-z0-9._-]+\z/

  @doc """
  The host `url` opens in a browser, lower-cased, in ASCII (punycode for an
  internationalised name) and without a trailing dot, or nil when `url` is
  not an http(s) link with a host.
  """
  @spec host(String.t() | nil) :: String.t() | nil
  def host(url) do
    case authority(url) do
      authority when is_binary(authority) ->
        authority
        |> String.split("@")
        |> List.last()
        |> strip_port()
        |> String.downcase()
        |> to_ascii()
        |> String.trim_trailing(".")
        |> nil_if_empty()

      _no_authority ->
        nil
    end
  end

  @doc "The name of the known meeting service `url` leads to, or nil."
  @spec service(String.t() | nil) :: String.t() | nil
  def service(url) do
    with authority when is_binary(authority) <- authority(url),
         %{"host" => host} <- Regex.named_captures(@plain_authority, String.downcase(authority)) do
      Enum.find_value(@services, fn {name, domains} ->
        if Enum.any?(domains, &on_domain?(host, &1)), do: name
      end)
    else
      _unknown -> nil
    end
  end

  @doc "Whether `url` leads to a known meeting service (`service/1`)."
  @spec known?(String.t() | nil) :: boolean()
  def known?(url), do: service(url) != nil

  defp on_domain?(host, domain), do: host == domain or String.ends_with?(host, "." <> domain)

  # A browser skips any run of slashes and backslashes after an http(s)
  # scheme, and ends the authority at the first of `/ \ ? #`.
  defp authority(url) when is_binary(url) do
    cleaned = url |> String.replace(["\t", "\n", "\r"], "") |> String.trim()

    case Regex.run(~r/\Ahttps?:[\/\\]*([^\/\\?#]*)/i, cleaned, capture: :all_but_first) do
      [authority] -> authority
      nil -> nil
    end
  end

  defp authority(_url), do: nil

  defp strip_port("[" <> _rest = ip_literal),
    do: ip_literal |> String.split("]", parts: 2) |> hd() |> Kernel.<>("]")

  defp strip_port(host_and_port), do: host_and_port |> String.split(":", parts: 2) |> hd()

  defp to_ascii(host) do
    if host =~ ~r/[^\x00-\x7F]/, do: punycode(host), else: host
  end

  # `:idna` exits on a label it refuses, and without STD3 rules lets through
  # ASCII a browser would not accept in a host, such as a full-width `@` it
  # maps to `@`; neither is shown as though it were a name.
  defp punycode(host) do
    ascii = host |> String.to_charlist() |> :idna.encode([:uts46]) |> List.to_string()
    if ascii =~ @ascii_host, do: ascii, else: URI.encode(host)
  catch
    kind, _reason when kind in [:exit, :error] -> URI.encode(host)
  end

  defp nil_if_empty(""), do: nil
  defp nil_if_empty(host), do: host
end
