defmodule IASC.Monitor do
  use GenServer
  require Logger

  @interval 1_000
  @pico 100   # reservas por segundo, por nodo, a partir de las cuales avisa

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # Se llama desde Vuelo. Es un cast, así que no frena la reserva.
  def reserva, do: GenServer.cast(__MODULE__, :reserva)

  def stats, do: GenServer.call(__MODULE__, :stats)

  @impl true
  def init(_) do
    :timer.send_interval(@interval, :tick)
    {:ok, %{count: 0, rate: 0}}
  end

  @impl true
  def handle_cast(:reserva, s), do: {:noreply, %{s | count: s.count + 1}}

  @impl true
  def handle_call(:stats, _from, s) do
    {:reply,
     %{
       node: node(),
       reservas_por_seg: s.rate,
       vuelos: length(Vuelos.VueloStore.all()),
       alertas: length(Alertas.AlertaStore.all()),
       procesos: :erlang.system_info(:process_count),
       memoria_mb: div(:erlang.memory(:total), 1_048_576)
     }, s}
  end

  @impl true
  def handle_info(:tick, s) do
    if s.count > @pico, do: Logger.warning("PICO DE DEMANDA en #{node()}: #{s.count} reservas/s")
    {:noreply, %{s | count: 0, rate: s.count}}
  end
end
