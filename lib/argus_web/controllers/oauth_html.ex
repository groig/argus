defmodule ArgusWeb.OAuthHTML do
  use ArgusWeb, :html

  embed_templates "oauth_html/*"

  defp scope_label("errors:read"), do: "Leer proyectos, incidencias y eventos."
  defp scope_label("errors:write"), do: "Resolver e ignorar incidencias."
end
