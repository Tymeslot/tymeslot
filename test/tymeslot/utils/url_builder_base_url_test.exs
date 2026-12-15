defmodule Tymeslot.Utils.UrlBuilderBaseUrlTest do
  @moduledoc """
  `UrlBuilder.base_url/0` is the base every booking link, RSVP link and email link
  is built on. It is pinned to the address the endpoint is configured to serve
  on rather than compared against `Endpoint.url/0`, which is the very call it
  makes and so can never disagree with it.
  """

  use ExUnit.Case, async: true

  @moduletag :utils

  import Tymeslot.Test.AppUrl

  alias Tymeslot.Utils.UrlBuilder

  describe "base_url/0" do
    test "is the configured scheme, host and port, with no trailing slash" do
      assert UrlBuilder.base_url() == app_url()
    end
  end

  describe "host/0" do
    test "is the host of the configured address" do
      assert UrlBuilder.host() == URI.parse(app_url()).host
    end
  end
end
