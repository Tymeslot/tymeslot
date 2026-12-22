defmodule Tymeslot.ThemeCustomizations.VideoProcessingTest do
  use Tymeslot.DataCase, async: true

  @moduletag :themes

  import Tymeslot.Factory

  alias Tymeslot.ThemeCustomizations
  alias Tymeslot.ThemeCustomizations.VideoProcessing

  @field "background_video_path"

  setup do
    profile = insert(:profile)

    {:ok, customization} =
      ThemeCustomizations.upsert_theme_customization(profile.id, "1", %{
        "background_type" => "video",
        "background_value" => "custom",
        @field => "uploads/clip.mp4"
      })

    :ok = VideoProcessing.subscribe(profile.id)
    %{profile: profile, customization: customization}
  end

  defp status(profile) do
    profile.id
    |> ThemeCustomizations.get_by_profile_and_theme("1")
    |> VideoProcessing.status(:background_video_path)
  end

  test "records and announces how a conversion ended", %{
    profile: %{id: profile_id} = profile,
    customization: customization
  } do
    assert status(profile) == nil

    assert :ok = VideoProcessing.settle(customization.id, @field, "uploads/clip.mp4", "failed")

    assert status(profile) == :failed
    assert_received {:theme_video_processed, ^profile_id}
  end

  test "records and announces nothing for a video that was replaced", %{
    profile: profile,
    customization: customization
  } do
    assert {:error, :replaced} =
             VideoProcessing.settle(customization.id, @field, "uploads/old.mp4", "failed")

    assert status(profile) == nil
    refute_received {:theme_video_processed, _profile_id}
  end
end
