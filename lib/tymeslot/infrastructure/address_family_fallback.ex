defmodule Tymeslot.Infrastructure.AddressFamilyFallback do
  @moduledoc """
  Whether a request that failed over IPv4 may be sent again over IPv6, and
  which of the two errors to report when both fail.

  IPv4 goes first because a host whose IPv6 is broken usually still has a route
  for it: packets are dropped rather than refused, so every new connection
  would wait out the connect timeout before IPv4 got its turn. The other order
  costs nothing: a server without an IPv4 address fails the lookup at once, and
  a host without an IPv4 route fails the connect at once.

  Only an error that says no connection was opened counts. `:timeout` is not
  one: Req reports a connect that timed out and a server that accepted the
  request but was slow to answer identically, and repeating the second would
  deliver a webhook or create an event twice.
  """

  # `:nxdomain` is a name with no address of the family asked for.
  @not_connected [:econnrefused, :enetunreach, :ehostunreach, :nxdomain]

  # The address is out of this machine's reach: there is none, no route to it,
  # or no support for or address of its family here.
  @out_of_reach [:nxdomain, :enetunreach, :ehostunreach, :eaddrnotavail, :eafnosupport]

  @doc """
  Whether `result` is an error from before any connection was opened, so that
  nothing of the request was sent.
  """
  @spec never_connected?(term()) :: boolean()
  def never_connected?({:error, %{reason: reason}}), do: reason in @not_connected
  def never_connected?(_result), do: false

  @doc """
  The result to report of a request whose `first` attempt never connected and
  was followed by `second`, over the other family.

  When the second address is out of this machine's reach that is the first one:
  on a host with IPv4 only, that a server refused the connection says more than
  that the host has no IPv6.
  """
  @spec reported(first, second) :: first | second when first: term(), second: term()
  def reported(first, {:error, %{reason: reason}}) when reason in @out_of_reach, do: first
  def reported(_first, second), do: second
end
