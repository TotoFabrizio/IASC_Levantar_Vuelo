defmodule IASC.Version do
  @moduledoc """
  Versionado para resolver conflictos al hacer merge entre nodos.
  Gana la entrada con mayor `updated_at`; ante empate, desempata el nombre
  del nodo de origen, así todos los nodos eligen siempre el mismo ganador.
  """

  # System.system_time/1 es hora Unix (UTC): no depende de la zona horaria de cada máquina.
  @doc """
  Marca la entrada con la hora actual (µs) y el nodo que la modificó. La marca es
  siempre mayor que la anterior de la misma entrada: si dos escrituras caen en el mismo
  tick de reloj (en Windows la resolución es baja), la segunda igual gana el merge.
  """
  def stamp(%{updated_at: prev, origin_node: _} = entry) do
    t = max(System.system_time(:microsecond), (prev || 0) + 1)
    %{entry | updated_at: t, origin_node: node()}
  end

  @doc "Devuelve la versión más nueva; si son iguales, se queda con `a`"
  def newest(a, b), do: if(rev(b) > rev(a), do: b, else: a)

  defp rev(%{updated_at: t, origin_node: n}), do: {t || 0, to_string(n)}
end
