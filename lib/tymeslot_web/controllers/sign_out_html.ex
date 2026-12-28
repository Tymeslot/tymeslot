defmodule TymeslotWeb.SignOutHTML do
  @moduledoc """
  The page that passes someone signing out on to their identity provider, to
  be signed out there too.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  attr :url, :string, required: true, doc: "The provider's logout URL"

  @doc """
  Shown for an instant while the page's refresh takes the visitor to their
  identity provider, with a link for a browser that does not follow it.
  """
  @spec leaving(map()) :: Phoenix.LiveView.Rendered.t()
  def leaving(assigns) do
    ~H"""
    <main class="flex min-h-screen items-center justify-center bg-linear-to-br from-turquoise-50 via-white to-cyan-50 p-4">
      <div class="w-full max-w-md rounded-token-2xl bg-white p-8 text-center shadow-glass-lg">
        <div class="mx-auto flex h-16 w-16 items-center justify-center rounded-token-full bg-turquoise-100 text-turquoise-600">
          <.icon name="hero-arrow-right-on-rectangle" class="h-9 w-9" />
        </div>

        <h1 class="mt-6 text-token-2xl font-bold text-tymeslot-800">
          {dgettext("auth", "Sign out")}
        </h1>

        <.action_link href={@url} class="mt-6 w-full" data-testid="sign-out-continue-to-provider">
          {dgettext("auth", "Sign out")}
        </.action_link>
      </div>
    </main>
    """
  end
end
