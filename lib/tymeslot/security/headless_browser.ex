defmodule Tymeslot.Security.HeadlessBrowser do
  @moduledoc """
  Recognises a browser whose user agent says it runs headless, as scripted
  browsers do unless told otherwise.

  Only tokens that name a headless engine count: `HeadlessChrome` and its
  siblings (`HeadlessEdg`), `PhantomJS` and `SlimerJS`. A missing, blank or
  unusual user agent does not, since privacy tools strip and rewrite the header
  for real people. A script that sets an ordinary user agent is not recognised.
  """

  @doc "Whether the user agent names a headless browser."
  @spec declared?(String.t() | nil) :: boolean()
  def declared?(user_agent) when is_binary(user_agent),
    do: user_agent =~ ~r/headless|phantomjs|slimerjs/i

  def declared?(nil), do: false
end
