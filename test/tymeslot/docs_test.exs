defmodule Tymeslot.DocsTest do
  use ExUnit.Case, async: true
  @moduletag :docs

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Docs

  test "article_url composes the default base with the slug" do
    without_scoped_config(:tymeslot, :docs_article_base_url)

    assert Docs.article_url("slack") == "https://tymeslot.app/docs/slack"
  end

  test "article_url follows an operator-configured base" do
    with_scoped_config(:tymeslot, :docs_article_base_url, "https://docs.example.com")

    assert Docs.article_url("slack") == "https://docs.example.com/slack"
  end

  test "article_url trims a trailing slash on the configured base" do
    with_scoped_config(:tymeslot, :docs_article_base_url, "https://docs.example.com/")

    assert Docs.article_url("slack") == "https://docs.example.com/slack"
  end
end
