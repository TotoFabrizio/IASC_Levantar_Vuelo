defmodule Vuelos.VueloDynamicSupervisor do
  alias Vuelos.{Vuelo, VueloStore}

  @doc """
  Datos obligatorios: id, aircraft_type, origin, destination, departure_at,
  offer_expires_at y seats (%{ventana: n, pasillo: n, entre_asientos: n}).
  """
  def create_vuelo(datos) when is_map(datos) do
    with :ok <- Vuelo.validar(datos) do
      Horde.DynamicSupervisor.start_child(IASC.HordeSupervisor, {Vuelo, datos})
    end
  end

  def delete_vuelo(id) do
    case Horde.Registry.lookup(IASC.HordeRegistry, {:vuelo, id}) do
      [{pid, _}] ->
        result = Horde.DynamicSupervisor.terminate_child(IASC.HordeSupervisor, pid)
        VueloStore.delete_everywhere(id)
        result

      [] ->
        {:error, :not_found}
    end
  end
end
