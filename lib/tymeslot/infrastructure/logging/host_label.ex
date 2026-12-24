defmodule Tymeslot.Infrastructure.Logging.HostLabel do
  @moduledoc """
  What a log line calls the server a request went to.

  A service every deployment talks to (Google, Microsoft, Zoom, ...) is logged
  by its host name. Any other host was chosen by a customer: a home server or
  an employer's Nextcloud, whose name or address can identify them. It is
  logged as its `Redactor.fingerprint/1`, which still ties together the lines
  about one server.

  The shared hosts are listed rather than the customers' recognised, so a host
  nobody thought of is fingerprinted. A service that gives each customer a
  subdomain (`acme.zoom.us`) is listed by its exact hosts only.
  """

  alias Tymeslot.Infrastructure.Logging.Redactor

  @shared_hosts MapSet.new(~w(
    accounts.google.com
    calendar.google.com
    www.google.com
    graph.microsoft.com
    login.microsoftonline.com
    outlook.live.com
    outlook.office.com
    outlook.office365.com
    api.zoom.us
    zoom.us
    api.whereby.dev
    api.stripe.com
    connect.stripe.com
    api.telegram.org
    hooks.slack.com
    slack.com
    api.github.com
    github.com
    dav.mailbox.org
    api.ahasend.com
    api.mailgun.net
    api.postmarkapp.com
    api.sendgrid.com
  ))

  # Services whose every subdomain is their own (`p110-caldav.icloud.com`).
  @shared_domains ~w(.googleapis.com .icloud.com)

  @doc """
  The label of `host`: the host itself for a shared service, its fingerprint
  for any other, `nil` for none. Case does not change the label.
  """
  @spec label(String.t() | nil) :: String.t() | nil
  def label(host) when host in [nil, ""], do: nil

  def label(host) when is_binary(host) do
    host = String.downcase(host)

    if shared?(host), do: host, else: Redactor.fingerprint(host)
  end

  @doc """
  A process name for a log line, with the hosts in it labelled.

  A name registered in a `Registry` is reduced to its key, in which every
  string is taken for a host, as in a provider breaker's
  `{kind, provider, host}`.
  """
  @spec process_name(term()) :: atom() | String.t()
  def process_name(name) when is_atom(name), do: name

  def process_name({:via, Registry, {_registry, key}}),
    do: key |> label_strings() |> inspect()

  def process_name(name), do: name |> label_strings() |> inspect()

  defp label_strings(term) when is_binary(term), do: label(term)

  defp label_strings(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.map(&label_strings/1) |> List.to_tuple()

  defp label_strings(term), do: term

  defp shared?(host),
    do: MapSet.member?(@shared_hosts, host) or String.ends_with?(host, @shared_domains)
end
