defmodule IASC.Monitor do
  use GenServer
  require Logger

  @interval 10_000
  @pico 100   # reservas por intervalo, por nodo, a partir de las cuales avisa

  @eventos [:reservas, :compras, :rechazos, :consultas, :alertas]

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def stats, do: GenServer.call(__MODULE__, :stats)

  def evento(tipo) when tipo in @eventos, do: GenServer.cast(__MODULE__, {:evento, tipo})

  @impl true
  def init(_) do
    :timer.send_interval(@interval, :tick)
    cero = Map.new(@eventos, &{&1, 0})
    {:ok, %{count: cero, rate: cero}}
  end

  @impl true
  def handle_cast({:evento, tipo}, s) do
    {:noreply, put_in(s.count[tipo], s.count[tipo] + 1)}
  end

  @impl true
  def handle_call(:stats, _from, s) do
    {:reply,
     %{
      node: node(),
      reservas_por_intervalo: s.rate.reservas,
      compras_por_intervalo: s.rate.compras,
      rechazos_por_intervalo: s.rate.rechazos,
      consultas_por_intervalo: s.rate.consultas,
      alertas_por_intervalo: s.rate.alertas,
      vuelos: length(Vuelos.VueloStore.with_active_offer()),
      alertas: length(Alertas.AlertaStore.all()),
      procesos: :erlang.system_info(:process_count),
      memoria_mb: div(:erlang.memory(:total), 1_048_576)
     }, s}
  end

  @impl true
  def handle_info(:tick, s) do
    if s.count.reservas > @pico, do: Logger.warning("PICO DE DEMANDA en #{node()}: #{inspect(s.count)}")
    {:noreply, %{s | rate: s.count, count: Map.new(@eventos, &{&1, 0})}}
  end

  def stats_cluster do
    nodos = IASC.NodeObserver.app_nodes()
    respuestas = :erpc.multicall(nodos, __MODULE__, :stats, [], 2_000)

    {ok, caidos} =
      nodos
      |> Enum.zip(respuestas)
      |> Enum.split_with(&match?({_nodo, {:ok, _}}, &1))

    por_nodo = for {_nodo, {:ok, stats}} <- ok, do: stats

    %{
      nodos: por_nodo,
      sin_respuesta: for({nodo, _error} <- caidos, do: nodo),
      total: totalizar(por_nodo)
    }
  end

  @estadisticas [:reservas_por_intervalo, :compras_por_intervalo, :rechazos_por_intervalo,
           :consultas_por_intervalo, :alertas_por_intervalo, :procesos, :memoria_mb]


  def totalizar([]), do: %{}

  def totalizar(stats) do
    sumas = Map.new(@estadisticas,fn k -> {k, stats |> Enum.map(& &1[k]) |> Enum.sum()} end)

    # vuelos y alertas están replicados en todos los nodos: sumarlos los contaría N veces
    Map.merge(sumas, %{
      vuelos: stats |> Enum.map(& &1.vuelos) |> Enum.max(),
      alertas: stats |> Enum.map(& &1.alertas) |> Enum.max()
    })
  end
end
