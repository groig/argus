defmodule ArgusWeb.PageController do
  use ArgusWeb, :controller

  alias Argus.Accounts
  alias ArgusWeb.UserAuth

  @external_resource Path.expand("../../../docs/llms.txt", __DIR__)
  @agent_guide File.read!(@external_resource)

  def llms(conn, _params) do
    text(conn, @agent_guide)
  end

  def home(%{assigns: %{current_scope: %{user: %Accounts.User{} = user}}} = conn, _params) do
    redirect(conn, to: UserAuth.signed_in_path(user))
  end

  def home(conn, _params) do
    render(conn, :home)
  end

  def not_found(conn, _params) do
    send_resp(conn, :not_found, "Not found")
  end
end
