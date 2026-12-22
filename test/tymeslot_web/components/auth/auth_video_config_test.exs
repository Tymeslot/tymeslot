defmodule TymeslotWeb.Components.Auth.AuthVideoConfigTest do
  use ExUnit.Case, async: true

  @moduletag :auth
  @moduletag :unit

  alias TymeslotWeb.Components.Auth.AuthVideoConfig

  # The undigested names, as the config gives them: the digested copies exist
  # only in a release build.
  test "every background video source and the poster is a file we ship" do
    sources = Enum.map(AuthVideoConfig.auth_video_sources(), & &1.src)
    assert sources != []

    static = Application.app_dir(:tymeslot, "priv/static")

    assert Enum.reject(
             [AuthVideoConfig.auth_video_poster() | sources],
             &File.regular?(Path.join(static, &1))
           ) == []
  end
end
