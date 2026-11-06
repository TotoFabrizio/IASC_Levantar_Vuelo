defmodule Vuelos.VueloDynamicSupervisor do
  alias Vuelos.{Vuelo, VueloStore}

  @doc """
  El id lo genera el sistema y se devuelve como {:ok, id, pid}.
  Datos obligatorios: aircraft_type, origin, destination, departure_at,
  offer_expires_at y seats (%{ventana: n, pasillo: n, entre_asientos: n}).
  """
  def create_vuelo(datos) when is_map(datos) do
    id = Vuelo.new_id()

    spec =
      datos
      |> Map.take([:aircraft_type, :origin, :destination, :departure_at, :offer_expires_at, :seats])
      |> Map.put(:id, id)

    with :ok <- Vuelo.validar(spec),
         {:ok, pid} <- Horde.DynamicSupervisor.start_child(IASC.HordeSupervisor, {Vuelo, spec}) do
      {:ok, id, pid}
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
