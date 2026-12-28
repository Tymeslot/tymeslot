defmodule Tymeslot.AddressFormTestHelpers do
  @moduledoc """
  Reads which form of address a rendered German page is in.
  """

  import ExUnit.Assertions

  @doc """
  Asserts that `page`, a rendered page or a flash, says `said` and not its
  other form `unsaid`, and that no `<<usual|other>>` marker of a catalogue
  reached it (`Tymeslot.AddressForm`), escaped or not.
  """
  @spec assert_addressed(String.t(), String.t(), String.t()) :: String.t()
  def assert_addressed(page, said, unsaid) do
    assert page =~ said
    refute page =~ unsaid

    for marker <- ["&lt;&lt;", "&gt;&gt;", "<<", ">>"], do: refute(page =~ marker)

    page
  end
end
