defmodule IASC.Version do
  def stamp(%{updated_at: prev, origin_node: _} = entry) do
    t = max(System.system_time(:microsecond), (prev || 0) + 1)
    %{entry | updated_at: t, origin_node: node()}
  end

  @doc "Devuelve la versión más nueva; si son iguales, se queda con `a`"
  def newest(a, b), do: if(rev(b) > rev(a), do: b, else: a)

  defp rev(%{updated_at: t, origin_node: n}), do: {t || 0, to_string(n)}
end
