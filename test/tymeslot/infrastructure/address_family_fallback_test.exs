defmodule Tymeslot.Infrastructure.AddressFamilyFallbackTest do
  use ExUnit.Case, async: true

  @moduletag :infrastructure
  @moduletag :unit

  alias Tymeslot.Infrastructure.AddressFamilyFallback

  describe "never_connected?/1" do
    for reason <- [:econnrefused, :enetunreach, :ehostunreach, :nxdomain] do
      test "is true of #{reason}" do
        assert AddressFamilyFallback.never_connected?(error(unquote(reason)))
      end
    end

    # The server may have received the request before either of these.
    for reason <- [:timeout, :closed] do
      test "is false of #{reason}" do
        refute AddressFamilyFallback.never_connected?(error(unquote(reason)))
      end
    end

    test "is false of an answer, and of an error without a reason" do
      refute AddressFamilyFallback.never_connected?({:ok, %Req.Response{status: 503}})
      refute AddressFamilyFallback.never_connected?({:error, %RuntimeError{message: "no"}})
    end
  end

  describe "reported/2" do
    for reason <- [:nxdomain, :enetunreach, :ehostunreach, :eaddrnotavail, :eafnosupport] do
      test "is the first error when the second address is out of reach with #{reason}" do
        assert AddressFamilyFallback.reported(error(:econnrefused), error(unquote(reason))) ==
                 error(:econnrefused)
      end
    end

    test "is the second result when the second address was reachable" do
      answer = {:ok, %Req.Response{status: 200}}

      assert AddressFamilyFallback.reported(error(:enetunreach), answer) == answer

      assert AddressFamilyFallback.reported(error(:enetunreach), error(:econnrefused)) ==
               error(:econnrefused)
    end
  end

  defp error(reason), do: {:error, %Req.TransportError{reason: reason}}
end
