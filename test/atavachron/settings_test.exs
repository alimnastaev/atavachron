defmodule Atavachron.SettingsTest do
  # Named processes that use the database, so these run serially.
  use Atavachron.DataCase, async: false

  alias Atavachron.{Admission, Settings}
  alias Atavachron.Records.Setting

  @settings :settings_test
  @admission :settings_test_admission

  defp start_settings, do: start_supervised!({Settings, name: @settings, admission: @admission})

  test "the first start creates the row, with a limit of 1" do
    start_settings()
    assert Settings.limit(@settings) == 1
    assert Repo.aggregate(Setting, :count) == 1
  end

  test "a new limit is persisted, survives a restart and reaches the controller" do
    Process.register(self(), @admission)
    start_settings()

    assert :ok = Settings.set_limit(@settings, 3)
    assert_receive {:"$gen_cast", {:set_limit, 3}}

    :ok = stop_supervised(Settings)
    start_settings()
    assert Settings.limit(@settings) == 3
  end

  test "an invalid limit is refused and changes nothing" do
    Process.register(self(), @admission)
    start_settings()

    assert {:error, %Ecto.Changeset{}} = Settings.set_limit(@settings, 4)
    assert Settings.limit(@settings) == 1
    refute_received {:"$gen_cast", _}
  end

  test "the controller starts with the saved limit and follows changes" do
    start_settings()
    :ok = Settings.set_limit(@settings, 2)

    start_supervised!(
      {Admission.Supervisor,
       sup_name: :settings_test_admission_sup,
       name: @admission,
       attempt_sup: :settings_test_attempts,
       runner: :unused,
       cleaner: fn _worker -> :ok end,
       workers: [],
       limit: {:settings, @settings},
       notify: fn _event -> :ok end}
    )

    assert %{limit: 2} = Admission.snapshot(@admission)

    :ok = Settings.set_limit(@settings, 0)
    assert %{limit: 0} = Admission.snapshot(@admission)
  end
end
