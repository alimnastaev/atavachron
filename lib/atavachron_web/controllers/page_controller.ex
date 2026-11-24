defmodule AtavachronWeb.PageController do
  use AtavachronWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
