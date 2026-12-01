defmodule TymeslotWeb.E2E.ConsoleLog do
  @moduledoc """
  Writes the browser console of every E2E test to one file, opened by
  `test_helper.exs`, instead of the test output. The Playwright driver calls
  `log/3` for each console message and uncaught page error.
  """

  @behaviour PlaywrightEx.JsLogger

  @key {__MODULE__, :device}

  @doc """
  Opens `path` for writing, truncating it, as the file `log/3` appends to
  for the rest of the run.
  """
  @spec open!(Path.t()) :: :ok
  def open!(path) do
    :persistent_term.put(@key, File.open!(path, [:write, :utf8]))
  end

  @impl PlaywrightEx.JsLogger
  def log(level, text, _message) do
    case :persistent_term.get(@key, nil) do
      nil -> :ok
      device -> IO.puts(device, "[#{level}] #{text}")
    end
  end
end
