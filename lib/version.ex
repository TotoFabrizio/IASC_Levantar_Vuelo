defmodule IASC.Version do
  @moduledoc """
  Versionado para resolver conflictos al hacer merge entre nodos.
  Gana la entrada con mayor `updated_at`; ante empate, desempata el nombre
  del nodo de origen, así todos los nodos eligen siempre el mismo ganador.
  """

  # System.system_time/1 es hora Unix (UTC): no depende de la zona horaria de cada máquina.
  @doc "Marca la entrada con la hora actual (µs) y el nodo que la modificó"
  def stamp(%{updated_at: _, origin_node: _} = entry),
    do: %{entry | updated_at: System.system_time(:microsecond), origin_node: node()}

  @doc "Devuelve la versión más nueva; si son iguales, se queda con `a`"
  def newest(a, b), do: if(rev(b) > rev(a), do: b, else: a)

  defp rev(%{updated_at: t, origin_node: n}), do: {t || 0, to_string(n)}
end
