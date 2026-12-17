defmodule Tymeslot.Profiles.RouteReservedUsernameTest do
  @moduledoc """
  A username is the first segment of a booking link, so every route that
  starts with a fixed word must have that word reserved, or it takes over the
  links of a host who chose it.
  """

  use ExUnit.Case, async: true

  @moduletag :profiles

  import Tymeslot.ConfigTestHelpers

  alias Phoenix.Router
  alias Tymeslot.Profiles.ReservedPaths
  alias Tymeslot.Security.FieldValidators.UsernameValidator
  alias TymeslotWeb.Plugs.RejectScannerProbesPlug

  test "the first segment of every route is reserved" do
    segments =
      for %{path: "/" <> path} <- Router.routes(TymeslotWeb.Router),
          [segment | _rest] = String.split(path, "/"),
          UsernameValidator.validate(segment) == :ok,
          uniq: true,
          do: segment

    assert "free-busy" in segments
    assert Enum.reject(segments, &ReservedPaths.reserved?/1) == []
  end

  test "every username the scanner probe guard refuses is reserved, brand names allowed or not" do
    segments =
      Enum.filter(
        RejectScannerProbesPlug.first_segments(),
        &(UsernameValidator.validate(&1) == :ok)
      )

    assert "wp-admin" in segments
    assert Enum.reject(segments, &ReservedPaths.system_reserved?/1) == []
  end

  test "a deployment can reserve words of its own" do
    refute ReservedPaths.reserved?("our-landing-page")

    with_scoped_config(:tymeslot, :extra_reserved_usernames, ["our-landing-page"])

    assert ReservedPaths.reserved?("our-landing-page")
  end
end
