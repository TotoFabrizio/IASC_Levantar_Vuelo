defmodule Vuelos.Vuelo do
  use GenServer
  require Logger

  alias Vuelos.VueloStore
  alias Notificador.Notificador

  @seat_types [:ventana, :pasillo, :entre_asientos]
  @required [:id, :aircraft_type, :origin, :destination, :departure_at, :offer_expires_at, :seats]

  @enforce_keys @required
  defstruct @required ++
              [reservas: %{}, estado: :abierto, motivo_cierre: nil, updated_at: nil, origin_node: nil]


  @max_timer_ms 4_294_967_295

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

  defp validar_seats(seats) when is_map(seats) and map_size(seats) > 0 do
    ok? =
      Enum.all?(seats, fn {tipo, n} ->
        tipo in @seat_types and is_integer(n) and n >= 0
      end)

    if ok?, do: :ok, else: {:error, {:invalid_seats, @seat_types}}
  end

  defp validar_seats(_), do: {:error, {:invalid_seats, @seat_types}}

  # --- API cliente ---


  def reservar(id, persona), do: GenServer.call(via(id), {:reservar, persona})


  def elegir_asientos(id, reserva_id, %{} = pedido),
    do: GenServer.call(via(id), {:elegir_asientos, reserva_id, pedido})

  def get_reserva(id, reserva_id), do: GenServer.call(via(id), {:get_reserva, reserva_id})

  def get(id), do: GenServer.call(via(id), :get)

  @doc "Pide al proceso (local) que adopte la versión más nueva del store"
  def refresh(pid) when is_pid(pid), do: GenServer.cast(pid, :refresh)

  # --- Callbacks ---

  @impl true
  def init(%{id: id} = datos) do
    Process.flag(:trap_exit, true)
    Logger.info("Process created... Vuelo: #{id}")


    state = VueloStore.get(id) || build_state(datos)

    if(!VueloStore.get(id)) do
      Notificador.vuelo_nuevo(state)
    end

    VueloStore.put(state)
    {:ok, state, {:continue, :iniciar_cierre}}
  end


  @impl true
  def handle_continue(:iniciar_cierre, %{estado: :abierto} = state) do
    if expired?(state) do
      {:noreply, cerrar(state, :oferta_vencida), {:continue, :replicate}}
    else
      programar_cierre(state)
      {:noreply, state, {:continue, :replicate}}
    end
  end

  def handle_continue(:iniciar_cierre, state), do: {:noreply, state, {:continue, :replicate}}

  def handle_continue(:replicate, state) do
    VueloStore.replicate(state)
    {:noreply, state}
  end

  # Solo se llama con vuelos abiertos (desde :iniciar_cierre y :fin_oferta)
  defp programar_cierre(%{estado: :abierto} = state) do
    ms = DateTime.diff(state.offer_expires_at, DateTime.utc_now(), :millisecond)
    Process.send_after(self(), :fin_oferta, ms |> max(0) |> min(@max_timer_ms))
  end

  defp build_state(datos) do
    IASC.Version.stamp(struct!(__MODULE__,
      id: datos.id,
      aircraft_type: datos.aircraft_type,
      origin: datos.origin,
      destination: datos.destination,
      departure_at: a_minuto(datos.departure_at),
      offer_expires_at: a_minuto(datos.offer_expires_at),
      seats: Map.merge(Map.new(@seat_types, &{&1, 0}), Map.take(datos.seats, @seat_types))
    ))
  end

  def a_minuto(%DateTime{} = dt) do
    %DateTime{dt | second: 0, microsecond: {0, 0}}
  end

  @impl true
  def handle_call(:get, _from, state), do: {:reply, state, state}

  def handle_call({:get_reserva, reserva_id}, _from, state) do
    case Map.fetch(state.reservas, reserva_id) do
      {:ok, reserva} -> {:reply, {:ok, reserva}, state}
      :error -> {:reply, {:error, :reserva_not_found}, state}
    end
  end


  def handle_call({:reservar, persona}, _from, state) do
    with :ok <- validar_abierto(state),
         :ok <- validar_persona(persona),
         :ok <- validar_oferta(state) do
      reserva = %{
        id: new_id(),
        persona: persona,
        estado: :pendiente,
        asientos: nil,
        creada_at: DateTime.utc_now()
      }

      new_state = guardar(%{state | reservas: Map.put(state.reservas, reserva.id, reserva)})
      IASC.Monitor.evento(:reservas)
      {:reply, {:ok, reserva.id}, new_state, {:continue, :replicate}}
    else
      {:error, _} = error ->
        IASC.Monitor.evento(:rechazos)
        {:reply, error, state}
    end
  end

  def handle_call({:elegir_asientos, reserva_id, pedido}, _from, state) do
    with :ok <- validar_abierto(state),
         {:ok, reserva} <- reserva_pendiente(state, reserva_id),
         :ok <- validar_oferta(state),
         :ok <- validar_pedido(pedido),
         :ok <- validar_disponibilidad(state.seats, pedido) do
      new_seats = Map.merge(state.seats, pedido, fn _tipo, disp, tomados -> disp - tomados end)
      reserva = %{reserva | estado: :confirmada, asientos: pedido}

      new_state = %{state | seats: new_seats, reservas: Map.put(state.reservas, reserva_id, reserva)}

      Logger.info("Compra confirmada: #{reserva.persona} en vuelo #{state.id} #{inspect(pedido)}")

      new_state =
        if completo?(new_state), do: cerrar(new_state, :completo), else: guardar(new_state)
      IASC.Monitor.evento(:compras)
      {:reply, {:ok, reserva}, new_state, {:continue, :replicate}}
    else
      {:error, _} = error ->
        IASC.Monitor.evento(:rechazos)
        {:reply, error, state}
    end
  end

  defp guardar(state) do
    new_state = IASC.Version.stamp(state)
    VueloStore.put(new_state)
    new_state
  end

  defp completo?(state), do: Enum.all?(state.seats, fn {_tipo, n} -> n == 0 end)

  defp cerrar(state, motivo) do
    reservas =
      Map.new(state.reservas, fn
        {id, %{estado: :pendiente} = r} -> {id, %{r | estado: :cancelada}}
        par -> par
      end)

    new_state = guardar(%{state | estado: :cerrado, motivo_cierre: motivo, reservas: reservas})

    Logger.info("Vuelo #{state.id} cerrado (#{motivo})")
    Notificador.vuelo_cerrado(new_state)
    new_state
  end

  defp validar_abierto(%{estado: :abierto}), do: :ok
  defp validar_abierto(_), do: {:error, :vuelo_cerrado}

  defp validar_persona(persona) when is_binary(persona) and persona != "", do: :ok
  defp validar_persona(_), do: {:error, :invalid_persona}

  defp reserva_pendiente(state, reserva_id) do
    case Map.fetch(state.reservas, reserva_id) do
      {:ok, %{estado: :pendiente} = reserva} -> {:ok, reserva}
      {:ok, %{estado: estado}} -> {:error, {:reserva_no_pendiente, estado}}
      :error -> {:error, :reserva_not_found}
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
      for {tipo, n} <- pedido, seats[tipo] < n, into: %{} do
        {tipo, n - seats[tipo]}
      end

    if faltantes == %{},
      do: :ok,
      else: {:error, {:not_enough_seats, %{faltantes: faltantes, disponibles: seats}}}
  end


  @impl true
  def handle_info({:EXIT, _from, reason}, state)
      when reason in [:name_conflict, {:shutdown, :name_conflict}] do
    Logger.warning("Conflicto de nombre, termina el proceso duplicado: #{inspect(state.id)}")
    {:stop, {:shutdown, :name_conflict}, state}
  end

  def handle_info(:fin_oferta, %{estado: :abierto} = state) do
    if expired?(state) do
      {:noreply, cerrar(state, :oferta_vencida), {:continue, :replicate}}
    else
      programar_cierre(state)
      {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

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
