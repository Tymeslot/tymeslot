defmodule Tymeslot.Security.HeadlessBrowserTest do
  use ExUnit.Case, async: true

  @moduletag :security
  @moduletag :unit

  alias Tymeslot.Security.HeadlessBrowser

  describe "declared?/1" do
    test "recognises user agents that name a headless engine, in any case" do
      for user_agent <- [
            "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) HeadlessChrome/159.0.0.0 Safari/537.36",
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) HeadlessEdg/126.0.0.0",
            "Mozilla/5.0 (Unknown; Linux x86_64) AppleWebKit/538.1 (KHTML, like Gecko) PhantomJS/2.1.1 Safari/538.1",
            "Mozilla/5.0 (X11; Linux x86_64; rv:59.0) Gecko/20100101 SlimerJS/1.0.0",
            "headlesschrome/159"
          ] do
        assert HeadlessBrowser.declared?(user_agent), "not recognised: #{user_agent}"
      end
    end

    test "leaves ordinary browsers, in-app browsers and absent user agents alone" do
      for user_agent <- [
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36",
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 WhatsApp/2.24",
            "unknown",
            "",
            nil
          ] do
        refute HeadlessBrowser.declared?(user_agent), "wrongly recognised: #{inspect(user_agent)}"
      end
    end
  end
end
