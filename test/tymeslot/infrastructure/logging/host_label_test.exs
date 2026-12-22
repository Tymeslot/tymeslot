defmodule Tymeslot.Infrastructure.Logging.HostLabelTest do
  use ExUnit.Case, async: true

  @moduletag :infrastructure

  alias Tymeslot.Infrastructure.Logging.HostLabel
  alias Tymeslot.Infrastructure.Logging.Redactor

  describe "label/1" do
    test "names a shared provider's host" do
      for host <- ~w(www.googleapis.com graph.microsoft.com p110-caldav.icloud.com) do
        assert HostLabel.label(host) == host
      end
    end

    test "fingerprints a customer's host, whatever its case" do
      fingerprint = Redactor.fingerprint("cloud.jane-doe.example")

      assert HostLabel.label("cloud.jane-doe.example") == fingerprint
      assert HostLabel.label("Cloud.Jane-Doe.Example") == fingerprint
      assert fingerprint =~ ~r/\A[0-9a-f]{8}\z/
    end

    test "fingerprints a host that only resembles a shared one" do
      for host <- ~w(acme.zoom.us evilgoogleapis.com graph.microsoft.com.example.com) do
        assert HostLabel.label(host) == Redactor.fingerprint(host)
      end
    end

    test "has no label for a missing host" do
      assert HostLabel.label(nil) == nil
      assert HostLabel.label("") == nil
    end
  end

  describe "process_name/1" do
    test "keeps an atom name" do
      assert HostLabel.process_name(:calendar_breaker_google) == :calendar_breaker_google
    end

    test "reduces a registered name to its key, with the host labelled" do
      name = {:via, Registry, {SomeRegistry, {:calendar, :caldav, "cloud.jane-doe.example"}}}

      assert HostLabel.process_name(name) ==
               inspect({:calendar, :caldav, Redactor.fingerprint("cloud.jane-doe.example")})
    end

    test "labels a host in a nested key" do
      name = {:via, Registry, {SomeRegistry, {:scope, {:video, :mirotalk, "meet.jane.example"}}}}

      refute HostLabel.process_name(name) =~ "jane"
      assert HostLabel.process_name(name) =~ ":mirotalk"
    end
  end
end
