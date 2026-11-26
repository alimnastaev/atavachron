defmodule Atavachron.TokenFileTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Atavachron.TokenFile

  @fake "test-org/0000/1111/not-a-real-token"

  setup do
    before_token = Application.get_env(:atavachron, :sprites_token)
    before_file = Application.get_env(:atavachron, :sprites_token_file)

    on_exit(fn ->
      restore(:sprites_token, before_token)
      restore(:sprites_token_file, before_file)
    end)
  end

  defp restore(key, nil), do: Application.delete_env(:atavachron, key)
  defp restore(key, value), do: Application.put_env(:atavachron, key, value)

  defp write(dir, contents, mode) do
    path = Path.join(dir, "sprites_token")
    File.write!(path, contents)
    File.chmod!(path, mode)
    path
  end

  @tag :tmp_dir
  test "reads a private file and trims the trailing newline", %{tmp_dir: dir} do
    assert {:ok, @fake} = TokenFile.read(write(dir, @fake <> "\n", 0o600))
  end

  @tag :tmp_dir
  test "refuses a file that group or other users can read", %{tmp_dir: dir} do
    assert {:error, :loose_permissions} = TokenFile.read(write(dir, @fake, 0o644))
    assert {:error, :loose_permissions} = TokenFile.read(write(dir, @fake, 0o640))
  end

  @tag :tmp_dir
  test "refuses missing files, directories, empty and malformed contents", %{tmp_dir: dir} do
    assert {:error, :enoent} = TokenFile.read(Path.join(dir, "missing"))
    assert {:error, :not_regular_file} = TokenFile.read(dir)
    assert {:error, :malformed} = TokenFile.read(write(dir, "\n", 0o600))
    assert {:error, :malformed} = TokenFile.read(write(dir, "two words", 0o600))
  end

  test "load does nothing without a configured path" do
    Application.delete_env(:atavachron, :sprites_token_file)
    Application.put_env(:atavachron, :sprites_token, "unchanged")
    assert :skipped = TokenFile.load()
    assert Application.get_env(:atavachron, :sprites_token) == "unchanged"
  end

  @tag :tmp_dir
  test "load sets the token only from a valid file and never logs it", %{tmp_dir: dir} do
    path = write(dir, @fake, 0o644)
    Application.put_env(:atavachron, :sprites_token, "unchanged")
    Application.put_env(:atavachron, :sprites_token_file, path)

    log = capture_log(fn -> assert {:error, :loose_permissions} = TokenFile.load() end)
    refute log =~ @fake
    assert Application.get_env(:atavachron, :sprites_token) == "unchanged"

    File.chmod!(path, 0o600)
    log = capture_log(fn -> assert :ok = TokenFile.load() end)
    refute log =~ @fake
    assert Application.get_env(:atavachron, :sprites_token) == @fake
  end
end
