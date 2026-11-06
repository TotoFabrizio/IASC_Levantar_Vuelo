defmodule Vuelos.Vuelo do
  use GenServer
  require Logger

  alias Vuelos.VueloStore
  alias Notificador.Notificador

  @seat_types [:ventana, :pasillo, :entre_asientos]
  @required [:id, :aircraft_type, :origin, :destination, :departure_at, :offer_expires_at, :seats]

  @enforce_keys @required
  defstruct @required ++ [:updated_at, :origin_node]

  @doc "ID aleatorio, único entre nodos y reinicios"
  def new_id, do: :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)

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

  # --- Validación ---

  @doc """
  Valida los datos de un vuelo. `offer_expires_at` y `seats` son obligatorios;
  `seats` debe tener los tres tipos (#{inspect(@seat_types)}) con enteros >= 0.
  """
  def validar(datos) when is_map(datos) do
    with [] <- Enum.filter(@required, &is_nil(Map.get(datos, &1))),
         :ok <- validar_fecha(datos.departure_at, :departure_at),
         :ok <- validar_fecha(datos.offer_expires_at, :offer_expires_at),
         :ok <- validar_seats(datos.seats) do
      :ok
    else
      [_ | _] = faltantes -> {:error, {:missing_keys, faltantes}}
      {:error, _} = error -> error
    end
  end

  def validar(_), do: {:error, :invalid_data}

  defp validar_fecha(%DateTime{}, _campo), do: :ok
  defp validar_fecha(_, campo), do: {:error, {:invalid_datetime, campo}}

  defp validar_seats(seats) when is_map(seats) do
    ok? =
      Enum.all?(@seat_types, fn t ->
        n = Map.get(seats, t)
        is_integer(n) and n >= 0
      end)

    if ok?, do: :ok, else: {:error, {:invalid_seats, @seat_types}}
  end

  defp validar_seats(_), do: {:error, {:invalid_seats, @seat_types}}

  # --- API cliente ---

  def reserve(id, %{} = pedido), do: GenServer.call(via(id), {:reserve, pedido})
  def get(id), do: GenServer.call(via(id), :get)

  @doc "Pide al proceso (local) que adopte la versión más nueva del store"
  def refresh(pid) when is_pid(pid), do: GenServer.cast(pid, :refresh)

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
    IASC.Version.stamp(struct!(__MODULE__,
      id: datos.id,
      aircraft_type: datos.aircraft_type,
      origin: datos.origin,
      destination: datos.destination,
      departure_at: a_minuto(datos.departure_at),
      offer_expires_at: a_minuto(datos.offer_expires_at),
      seats: Map.take(datos.seats, @seat_types),
      updated_at: nil,
      origin_node: nil
    ))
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

  def handle_call({:reserve, pedido}, _from, state) do
    with :ok <- validar_pedido(pedido),
        :ok <- validar_oferta(state),
        :ok <- validar_disponibilidad(state.seats, pedido) do
      new_seats = Map.merge(state.seats, pedido, fn _tipo, disponibles, pedidos -> disponibles - pedidos end)
      new_state = IASC.Version.stamp(%{state | seats: new_seats})

      VueloStore.put(new_state)
      IASC.Monitor.reserva()
      {:reply, {:ok, new_state}, new_state, {:continue, :replicate}}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp validar_pedido(pedido) do
    valido? =
      map_size(pedido) > 0 and
        Enum.all?(pedido, fn {tipo, n} -> tipo in @seat_types and is_integer(n) and n > 0 end)

    if valido?, do: :ok, else: {:error, :invalid_request}
  end

  defp validar_oferta(state),
    do: if(expired?(state), do: {:error, :offer_expired}, else: :ok)

  defp validar_disponibilidad(seats, pedido) do
    faltantes =
      for {tipo, n} <- pedido, Map.get(seats, tipo, 0) < n, into: %{} do
        {tipo, n - Map.get(seats, tipo, 0)}
      end

    if faltantes == %{}, do: :ok, else: {:error, {:not_enough_seats, faltantes}}
  end


  # Si Horde detecta el mismo nombre registrado en dos nodos (al reconectarse tras una
  # partición), le avisa a uno con {:shutdown, :name_conflict}. Como usamos trap_exit,
  # llega como mensaje: terminamos con razón :shutdown para que `transient` no lo reinicie.
  @impl true
  def handle_info({:EXIT, _from, reason}, state)
      when reason in [:name_conflict, {:shutdown, :name_conflict}] do
    Logger.warning("Conflicto de nombre, termina el proceso duplicado: #{inspect(state.id)}")
    {:stop, {:shutdown, :name_conflict}, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Después de un merge de stores, adopta la versión más nueva que haya en el store local
  @impl true
  def handle_cast(:refresh, state) do
    case VueloStore.get(state.id) do
      nil ->
        {:noreply, state}

      stored ->
        winner = IASC.Version.newest(state, stored)

        if winner == stored do
          {:noreply, winner}
        else
          # el estado del proceso es más nuevo que el guardado: lo guarda y lo replica
          VueloStore.put(winner)
          {:noreply, winner, {:continue, :replicate}}
        end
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
