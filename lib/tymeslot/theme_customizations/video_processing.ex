defmodule Tymeslot.ThemeCustomizations.VideoProcessing do
  @moduledoc """
  Where each uploaded theme video is in its conversion into smaller versions
  (`Tymeslot.Workers.VideoTranscoder`): read by the appearance settings,
  recorded by the worker, and announced so that an open page follows it.
  """

  alias Tymeslot.ThemeCustomizations.ThemeCustomizationQueries
  alias Tymeslot.ThemeCustomizations.ThemeCustomizationSchema

  @type status :: :pending | :completed | :failed | :missing

  @statuses %{
    "pending" => :pending,
    "completed" => :completed,
    "failed" => :failed,
    "missing" => :missing
  }

  @doc """
  The status of the video in the asset field `field` (such as
  `:background_video_path`), or `nil` when none was ever recorded. `:missing`
  is a video whose file is gone, so there is nothing to play. Every other
  failure is `:failed`, which leaves the uploaded original playing; which one
  it was is not stored.
  """
  @spec status(ThemeCustomizationSchema.t(), atom()) :: status() | nil
  def status(%ThemeCustomizationSchema{video_processing_status: statuses}, field),
    do: Map.get(@statuses, statuses[Atom.to_string(field)])

  @doc """
  Subscribes the caller to the outcomes of the profile's conversions, those of
  its booking pages included. Each arrives as
  `{:theme_video_processed, profile_id}`.
  """
  @spec subscribe(pos_integer()) :: :ok | {:error, term()}
  def subscribe(profile_id) when is_integer(profile_id),
    do: Phoenix.PubSub.subscribe(Tymeslot.PubSub, topic(profile_id))

  @doc """
  Records how the conversion of `video_path` ended and announces it. Returns
  `{:error, :replaced}`, announcing nothing, when `field` no longer holds that
  video.
  """
  @spec settle(pos_integer(), String.t(), String.t(), String.t()) :: :ok | {:error, :replaced}
  def settle(customization_id, field, video_path, status) do
    with {:ok, customization} <-
           ThemeCustomizationQueries.update_video_processing_status_for(
             customization_id,
             field,
             video_path,
             status
           ) do
      broadcast(customization.profile_id)
    end
  end

  # Best effort: a lost notice leaves an open page on the old status until it is
  # loaded again, so it never fails the job.
  defp broadcast(profile_id) do
    _sent =
      Phoenix.PubSub.broadcast(
        Tymeslot.PubSub,
        topic(profile_id),
        {:theme_video_processed, profile_id}
      )

    :ok
  end

  defp topic(profile_id), do: "theme_videos:#{profile_id}"
end
