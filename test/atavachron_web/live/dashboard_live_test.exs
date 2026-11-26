defmodule AtavachronWeb.DashboardLiveTest do
  use AtavachronWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  test "renders without the harness and says so", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/")

    assert html =~ "atavachron"
    assert html =~ "harness down"
    assert render_click(view, "chaos", %{}) =~ "The harness isn&#39;t running."
  end

  test "input from the browser is validated before it reaches the harness", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert render_click(view, "kill", %{"run" => "1; drop", "label" => "Z"}) =~
             "That attempt isn&#39;t running or queued."

    assert render_change(view, "set_limit", %{"limit" => "nine"}) =~
             "The limit is a whole number from 0 to 3."
  end
end
