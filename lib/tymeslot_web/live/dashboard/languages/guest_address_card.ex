defmodule TymeslotWeb.Dashboard.Languages.GuestAddressCard do
  @moduledoc """
  The card on the Languages page's Settings tab where the host chooses how
  their guests are addressed (German *Sie* or *du*).

  Shown only when the booking page is offered in a language with two forms of
  address (`Tymeslot.AddressForm.alternatives/0`). It shows the choice in
  force, the instance default for a host who never chose, and names the word
  each of those languages then uses. A host who chose can go back to following
  an instance default other than the usual form. Its event goes to the owning
  `LanguagesComponent` (`myself`).
  """
  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AddressForm
  alias Tymeslot.ContentTranslations.Languages
  alias Tymeslot.Locales
  alias Tymeslot.Profiles.GuestAddress

  attr :profile, :map, required: true
  attr :myself, :any, required: true

  @spec guest_address_card(map()) :: Phoenix.LiveView.Rendered.t()
  def guest_address_card(assigns) do
    assigns = assign(assigns, :examples, examples(assigns.profile))

    ~H"""
    <.card
      :if={@examples != []}
      title={dgettext("dashboard_languages", "How to address guests")}
      description={
        dgettext(
          "dashboard_languages",
          "Used on all your booking pages and in emails to guests. Texts you write yourself are not changed."
        )
      }
      icon="hero-chat-bubble-left-right"
      data-testid="guest-address"
    >
      <.segmented_control
        id="guest-address-form"
        value={GuestAddress.chosen(@profile)}
        on_change="set_guest_address"
        param="form"
        target={@myself}
        aria_label={dgettext("dashboard_languages", "How to address guests")}
        overflow={:wrap}
      >
        <:option value="usual" label={dgettext("dashboard_languages", "Usual for each language")} />
        <:option value="informal" label={dgettext("dashboard_languages", "Informal")} />
        <:option value="formal" label={dgettext("dashboard_languages", "Formal")} />
      </.segmented_control>
      <.action_button
        :if={resettable?(@profile)}
        id="guest-address-form-reset"
        class="mt-2"
        variant={:ghost}
        size={:sm}
        icon="hero-arrow-uturn-left-mini"
        phx-click="set_guest_address"
        phx-value-form=""
        phx-target={@myself}
      >
        {dgettext("dashboard_languages", "Use default")}
      </.action_button>
      <p class="mt-3 text-token-sm text-tymeslot-500" data-testid="guest-address-examples">
        {Enum.join(@examples, " · ")}
      </p>
    </.card>
    """
  end

  # The control always has one option chosen, so going back to the instance
  # default is its own button. While that default is the usual form, the
  # "usual" option already says the same, and the button would only puzzle.
  defp resettable?(profile),
    do: profile.guest_address_form != nil and GuestAddress.instance_default() != nil

  # What each offered language with two forms says under the choice in force:
  # "Deutsch: du".
  defp examples(profile) do
    form = GuestAddress.of_profile(profile)
    offered = Languages.offered(profile)

    for %{code: code, name: name} <- Locales.supported(:booking),
        code in offered,
        AddressForm.alternative(code) != nil,
        do: "#{name}: #{AddressForm.pronoun(code, form)}"
  end
end
