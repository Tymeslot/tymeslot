defmodule Tymeslot.EmailSending.Microsoft do
  @moduledoc """
  Sending through a connected Microsoft account, over Graph.

  The consent asks for permission to send and nothing else: a calendar
  connection to the same account is separate, and neither touches the other's
  access.
  """

  @behaviour Tymeslot.EmailSending.AccountProvider

  alias Tymeslot.EmailSending.AccountProvider
  alias Tymeslot.EmailSending.Microsoft.Graph
  alias Tymeslot.Integrations.Shared.MicrosoftConfig

  @impl AccountProvider
  def name, do: "Microsoft"

  @impl AccountProvider
  def config, do: MicrosoftConfig

  @impl AccountProvider
  def callback_path, do: "/auth/outlook/sending/callback"

  @impl AccountProvider
  def flow, do: :microsoft_sending

  @impl AccountProvider
  defdelegate sending_scope(), to: MicrosoftConfig

  @impl AccountProvider
  def authorize_params, do: %{response_mode: "query", prompt: "select_account"}

  @impl AccountProvider
  defdelegate token_scope(), to: MicrosoftConfig, as: :sending_scope

  @impl AccountProvider
  def refresh_token_days, do: 90

  # A granted scope comes back with or without the Graph address before it.
  @impl AccountProvider
  def send_granted?(scope) do
    scope
    |> String.split()
    |> Enum.any?(&(&1 |> String.split("/") |> List.last() |> String.downcase() == "mail.send"))
  end

  @impl AccountProvider
  def account(%{access_token: access_token}), do: Graph.account(access_token)

  @impl AccountProvider
  defdelegate send_mail(email, token), to: Graph
end
