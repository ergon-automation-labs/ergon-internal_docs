defmodule BotArmyInternalDocs.ReleaseTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyInternalDocs.Release

  test "a migration that succeeded is :ok" do
    assert Release.raise_on_error(:ok) == :ok
  end

  test "a migration that failed raises with the reason, so `eval` exits non-zero" do
    error =
      assert_raise RuntimeError, fn ->
        Release.raise_on_error({:error, %Postgrex.Error{postgres: %{code: :undefined_column}}})
      end

    assert error.message =~ "internal_docs migrations failed"
    assert error.message =~ "undefined_column"
  end
end
