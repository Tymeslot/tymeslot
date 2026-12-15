defmodule Tymeslot.Emails.HostAccent do
  @moduledoc """
  The colour a host's scheduling emails are drawn in: the custom colour of the
  booking page they are about, so a page and its emails match.

  Resolved when the email is rendered, from the resource's organiser and the
  booking page it was made through, so a queued email shows the colour in
  force when it is sent. Anything without a booking page of its own (the
  host's own page at `/<username>`, a dashboard calendar event) reads the
  host's own page.

  A host who uses one of a theme's preset schemes has chosen no colour of
  their own, and their emails keep the instance's accent.
  """

  alias Tymeslot.BookingPages
  alias Tymeslot.Profiles
  alias Tymeslot.ThemeCustomizations

  @doc "The host's custom booking-page colour for `resource`, or `nil`."
  @spec for_resource(map()) :: String.t() | nil
  def for_resource(%{organizer_user_id: user_id} = resource) when is_integer(user_id) do
    case Profiles.get_profile_by_user_id(user_id) do
      {:ok, profile} ->
        profile |> BookingPages.for_meeting(resource) |> ThemeCustomizations.custom_colour()

      {:error, :not_found} ->
        nil
    end
  end

  def for_resource(_resource), do: nil
end
