defmodule Tymeslot.ThemeCustomizations.LowVideoSweep do
  @moduledoc """
  Deletes the `-low.mp4` copies of uploaded theme videos.

  Releases up to 1.64 also encoded each uploaded video at 480 pixels high,
  into a file no browser ever plays, since the mobile version comes first for
  the same screens. The transcoder makes no such file
  (`Tymeslot.Media.Transcoder.variant_definitions/0`), and the clean-up of a
  replaced or removed video follows its list, so the copies already on disk
  are deleted by nothing but this.

  It runs once by itself, on the first boot after the upgrade, through
  `Tymeslot.Workers.LowVideoSweepWorker`; to run it again (after restoring an
  old uploads backup, say), use `Tymeslot.Release.delete_low_quality_videos/0`.

  Each file is derived from a stored video setting rather than found by its
  name, and one that is itself a stored video is left alone: an original may
  be called anything. Running it again is safe.
  """

  require Logger

  alias Tymeslot.Media.Uploads
  alias Tymeslot.ThemeCustomizations.DataTransform
  alias Tymeslot.ThemeCustomizations.Specs
  alias Tymeslot.ThemeCustomizations.ThemeCustomizationQueries

  @suffix "-low.mp4"

  @type report :: %{
          deleted: non_neg_integer(),
          freed_bytes: non_neg_integer(),
          failed: non_neg_integer()
        }

  @doc """
  Deletes the low-quality copy of every stored video, and returns how many
  were deleted, the bytes that freed, and how many could not be deleted
  (each reported by `Uploads.delete_safely/2`). The same counts are logged.
  """
  @spec run() :: report()
  def run do
    videos = stored_videos()

    report =
      videos
      |> MapSet.new(&(Path.rootname(&1) <> @suffix))
      |> MapSet.difference(videos)
      |> Enum.reduce(%{deleted: 0, freed_bytes: 0, failed: 0}, &delete/2)

    Logger.info("Low-quality video sweep finished", Map.to_list(report))
    report
  end

  # Absolute paths, so that two spellings of one file compare equal. A path
  # outside the upload directory is dropped.
  defp stored_videos do
    for customization <- ThemeCustomizationQueries.list_all(),
        {field, :video} <- Specs.for_theme(customization.theme_id).asset_fields(),
        path = DataTransform.to_settings(customization)[Atom.to_string(field)],
        {:ok, absolute} <- [Uploads.resolve(path)],
        into: MapSet.new(),
        do: absolute
  end

  defp delete(path, report) do
    with {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(path),
         :ok <- Uploads.delete_safely(path, %{operation: "low_video_sweep"}) do
      %{report | deleted: report.deleted + 1, freed_bytes: report.freed_bytes + size}
    else
      {:error, :enoent} -> report
      {:ok, _not_a_file} -> report
      {:error, _reason} -> %{report | failed: report.failed + 1}
    end
  end
end
