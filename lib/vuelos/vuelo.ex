defmodule Vuelos.Vuelo do
  use GenServer
  require Logger

  alias Vuelos.VueloStore
  alias Notificador.Notificador

  @seat_types [:ventana, :pasillo, :entre_asientos]
  @required [:id, :aircraft_type, :origin, :destination, :departure_at, :offer_expires_at, :seats]

  @enforce_keys @required
  defstruct @required

  def via(id), do: {:via, Horde.Registry, {IASC.HordeRegistry, {:vuelo, id}}}

  def child_spec(%{id: id} = datos) do
    %{
      id: {:vuelo, id},
      start: {__MODULE__, :start_link, [datos]},
      type: :worker,
      restart: :transient
    }
  end

  def start_link(%{id: id} = datos) do
    GenServer.start_link(__MODULE__, datos, name: via(id))
  end

  # --- API cliente ---

  def reserve(id, type, qty), do: GenServer.call(via(id), {:reserve, type, qty})
  def get(id), do: GenServer.call(via(id), :get)

  # --- Callbacks ---

  @impl true
  def init(%{id: id} = datos) do
    Process.flag(:trap_exit, true)
    Logger.info("Process created... Vuelo: #{id}")

    # Si el proceso fue reiniciado, recupera el estado guardado (con los asientos ya descontados)
    state = VueloStore.get(id) || build_state(datos)

    VueloStore.put(state)
    Notificador.vuelo_nuevo(state)
    {:ok, state, {:continue, :replicate}}
  end

  defp build_state(datos) do
    %__MODULE__{
      id: datos.id,
      aircraft_type: datos.aircraft_type,
      origin: datos.origin,
      destination: datos.destination,
      departure_at: a_minuto(datos.departure_at),
      offer_expires_at: a_minuto(datos.offer_expires_at),
      seats: Map.take(datos.seats, @seat_types)
    }
  end

  def a_minuto(%DateTime{} = dt) do
    %DateTime{dt | second: 0, microsecond: {0, 0}}
  end

  @impl true
  def handle_continue(:replicate, state) do
    VueloStore.replicate(state)
    {:noreply, state}
  end

  @impl true
  def handle_call(:get, _from, state), do: {:reply, state, state}

  def handle_call({:reserve, type, qty}, _from, state) do
    available = Map.get(state.seats, type, 0)

    cond do
      expired?(state) ->
        {:reply, {:error, :offer_expired}, state}

      available < qty ->
        {:reply, {:error, :not_enough_seats}, state}

      true ->
        new_state = put_in(state.seats[type], available - qty)
        VueloStore.put(new_state)
        {:reply, {:ok, new_state}, new_state, {:continue, :replicate}}
    end
  end

  defp expired?(%{offer_expires_at: exp}),
    do: DateTime.compare(DateTime.utc_now(), exp) != :lt

  def whereis(id) do
    case Horde.Registry.lookup(IASC.HordeRegistry, {:vuelo, id}) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end
end
