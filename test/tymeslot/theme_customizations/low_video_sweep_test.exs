defmodule Tymeslot.ThemeCustomizations.LowVideoSweepTest do
  @moduledoc """
  Deleting the low-quality copies of uploaded videos goes by the stored
  settings, on real files under a temporary upload root: only the copy of a
  stored video goes, never a video somebody uploaded.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :themes
  @moduletag sync: [:app_env, :file_system, :logger]

  import ExUnit.CaptureIO

  alias Tymeslot.Media.Transcoder
  alias Tymeslot.Release
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Test.UploadRoot
  alias Tymeslot.ThemeCustomizations.LowVideoSweep
  alias Tymeslot.Workers.LowVideoSweepWorker

  setup do
    UploadRoot.isolate("low_video_sweep")
    :ok
  end

  defp store(relative_path, content \\ "data") do
    absolute = UploadRoot.path(relative_path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
    absolute
  end

  defp customization_with_video(path, attrs \\ []) do
    insert(
      :theme_customization,
      Keyword.merge(
        [
          theme_id: "2",
          background_type: "video",
          background_value: "custom",
          background_video_path: path
        ],
        attrs
      )
    )
  end

  test "deletes the low copy and keeps the original and the versions browsers play" do
    video = "themes/7/2/videos/clip.mp4"
    customization_with_video(video)
    kept = Enum.map([video | Transcoder.derive_variant_paths(video)], &store/1)
    low = store("themes/7/2/videos/clip-low.mp4", "12345")
    assert length(kept) == 4

    assert LowVideoSweep.run() == %{deleted: 1, freed_bytes: 5, failed: 0}

    refute File.exists?(low)
    assert Enum.reject(kept, &File.exists?/1) == []

    assert LowVideoSweep.run() == %{deleted: 0, freed_bytes: 0, failed: 0}
  end

  test "covers a booking page's own video, and one not shown at the moment" do
    profile = insert(:profile)
    page = insert(:booking_page, profile: profile)

    customization_with_video("themes/8/2/videos/page.mp4", profile: profile, booking_page: page)

    customization_with_video("themes/8/2/videos/hidden.webm",
      profile: profile,
      background_type: "color",
      background_value: "#112233"
    )

    store("themes/8/2/videos/page-low.mp4")
    store("themes/8/2/videos/hidden-low.mp4")

    assert %{deleted: 2} = LowVideoSweep.run()
  end

  test "leaves alone an upload that has no low copy, and one with no video" do
    customization_with_video("themes/9/2/videos/fresh.mp4")
    insert(:theme_customization, theme_id: "1")
    original = store("themes/9/2/videos/fresh.mp4")

    assert %{deleted: 0, failed: 0} = LowVideoSweep.run()
    assert File.exists?(original)
  end

  test "never deletes a stored video whose own name ends the same way" do
    customization_with_video("themes/10/2/videos/clip.mp4")
    customization_with_video("themes/10/2/videos/clip-low.mp4")
    original = store("themes/10/2/videos/clip-low.mp4")
    unknown = store("themes/10/2/videos/other-low.mp4")

    assert %{deleted: 0} = LowVideoSweep.run()
    assert File.exists?(original)
    assert File.exists?(unknown)
  end

  test "the worker runs it and logs what it freed" do
    customization_with_video("themes/11/2/videos/clip.mp4")
    low = store("themes/11/2/videos/clip-low.mp4", "123")
    LogCapture.attach(scope: :test, logger_level: :info)

    assert :ok = perform_job(LowVideoSweepWorker, %{})

    refute File.exists?(low)

    assert %{meta: %{deleted: 1, freed_bytes: 3, failed: 0}} =
             LogCapture.await_log("Low-quality video sweep finished")
  end

  test "an operator can run it by hand and reads what it freed" do
    customization_with_video("themes/12/2/videos/clip.mp4")
    store("themes/12/2/videos/clip-low.mp4", "1234")

    printed =
      capture_io(fn ->
        assert Release.delete_low_quality_videos() == %{deleted: 1, freed_bytes: 4, failed: 0}
      end)

    assert printed =~ "low-quality videos deleted: 1, bytes freed: 4, not deleted: 0"
  end

  test "queues no second sweep while one is pending" do
    assert {:ok, %Oban.Job{conflict?: false}} = Oban.insert(LowVideoSweepWorker.new(%{}))
    assert {:ok, %Oban.Job{conflict?: true}} = Oban.insert(LowVideoSweepWorker.new(%{}))
  end
end
