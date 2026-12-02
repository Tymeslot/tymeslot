defmodule Tymeslot.Emails.EmailService.SeriesEmails do
  @moduledoc """
  The emails a booking series sends as one: its confirmation, its
  cancellation, and for a series held for approval its request and the
  answer when it is declined or expires.

  Each copy goes out through the organiser's sending identity, the one the
  job resolved for the series or, when none is attached, their current one
  (`Tymeslot.Emails.BookingDelivery`).
  """

  alias Tymeslot.Emails.BookingDelivery

  alias Tymeslot.Emails.Templates.{
    SeriesCancellation,
    SeriesConfirmation,
    SeriesRequest,
    SeriesRequestOutcome
  }

  @doc "Sends the series confirmation to the booker (`:attendee`) or the organiser."
  @spec send_series_confirmation(:attendee | :organizer, String.t(), map()) ::
          {:ok, any()} | {:error, any()}
  def send_series_confirmation(role, email, series_details),
    do: BookingDelivery.deliver(series_details, &SeriesConfirmation.render(role, email, &1))

  @doc "Sends the cancellation of several series sessions to the booker or the organiser."
  @spec send_series_cancellation(:attendee | :organizer, String.t(), map()) ::
          {:ok, any()} | {:error, any()}
  def send_series_cancellation(role, email, series_details),
    do: BookingDelivery.deliver(series_details, &SeriesCancellation.render(role, email, &1))

  @doc "Sends a series request to the organiser, or its acknowledgement to the booker."
  @spec send_series_request(:attendee | :organizer, String.t(), map()) ::
          {:ok, any()} | {:error, any()}
  def send_series_request(role, email, series_details),
    do: BookingDelivery.deliver(series_details, &SeriesRequest.render(role, email, &1))

  @doc "Tells the booker their series request was declined or expired."
  @spec send_series_request_outcome(:declined | :expired, String.t(), map()) ::
          {:ok, any()} | {:error, any()}
  def send_series_request_outcome(variant, email, series_details),
    do: BookingDelivery.deliver(series_details, &SeriesRequestOutcome.render(variant, email, &1))
end
