defmodule Tymeslot.Meetings.Attribution do
  @moduledoc """
  Where a booking came from: the campaign tags, referrer host and custom
  tracking parameters its booker arrived with, and the cookieless
  `visitor_hash` that joins the booking to their page view in
  `analytics_events`.

  It belongs to the booker. A one-to-one booking stores it on the meeting; a
  seat on a group meeting stores it on the participant (or, while its booker
  is paying, on the seat hold), since a slot's bookers each arrive their own
  way. `Tymeslot.Meetings.MeetingAnalyticsQueries.attributed_bookings/3`
  reads the two together.
  """

  import Ecto.Changeset

  alias Tymeslot.ChangesetValidators.TrackingParams

  @tags ~w(utm_source utm_medium utm_campaign utm_content utm_term referrer_host)a
  @fields @tags ++ ~w(tracking_params visitor_hash)a

  @doc "The columns that hold a booking's attribution, the same on every table."
  @spec fields() :: [atom()]
  def fields, do: @fields

  @doc "The attribution held by `source`, a booking's attrs or a stored row."
  @spec take(map()) :: map()
  def take(source), do: Map.take(source, @fields)

  @doc "The values that leave a row crediting its booking to nobody."
  @spec cleared() :: map()
  def cleared, do: Map.new(@fields, &{&1, nil})

  @doc "Bounds the attribution fields, which come from untrusted query strings."
  @spec validate(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  def validate(%Ecto.Changeset{} = changeset) do
    @tags
    |> Enum.reduce(changeset, &validate_length(&2, &1, max: 255))
    |> validate_length(:visitor_hash, max: 64)
    |> TrackingParams.validate_tracking_params(:tracking_params)
  end
end
