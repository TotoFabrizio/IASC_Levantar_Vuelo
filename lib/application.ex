defmodule IascHordeExample.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [ #libcluster
      IASC.HordeRegistry,

      {Vuelos.VueloStore, []},
      {Alertas.AlertaStore, []},
      Vuelos.Sync,
      Alertas.Sync,
      Notificador.Notificador,
      IASC.Monitor,

      # https://hexdocs.pm/horde/Horde.UniformQuorumDistribution.html
      {IASC.HordeSupervisor,
        [strategy: :one_for_one,
        distribution_strategy: Horde.UniformQuorumDistribution,
        process_redistribution: :active
      ]
        },

      IASC.NodeObserver.Supervisor, # node supervisor. Not from Horde
      {Cluster.Supervisor, [topologies(), [name: IASC.ClusterSupervisor]]},
    ]

    # See https://hexdocs.pm/elixir/Supervisor.html for other strategies and supported options
    opts = [strategy: :one_for_one, name: IascHordeExample.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Descubrimiento de nodos sin hostnames fijos: para escalar alcanza con levantar otro
  # nodo con la misma cookie. CLUSTER_STRATEGY elige la estrategia:
  #
  # - "gossip": cada nodo anuncia su nombre por UDP multicast (233.252.1.32:45892) y se
  #   conecta a los que escucha. Es la que sirve entre máquinas/contenedores. Si hay varias
  #   interfaces de red se puede fijar una con GOSSIP_MULTICAST_IF=<ip>.
  # - "local": se conecta a todos los nodos registrados en el epmd de esta máquina.
  #
  # En Windows Erlang ignora `reuseaddr` en UDP, así que solo un nodo por máquina puede
  # escuchar el puerto de gossip (el segundo falla con :eaddrinuse). Por eso ahí el
  # default es "local"; en Linux/macOS/Docker es "gossip".
  defp topologies do
    default = if match?({:win32, _}, :os.type()), do: "local", else: "gossip"

    case System.get_env("CLUSTER_STRATEGY", default) do
      "local" ->
        [vuelos: [strategy: Cluster.Strategy.LocalEpmd]]

      "gossip" ->
        config =
          case System.get_env("GOSSIP_MULTICAST_IF") do
            nil -> []
            ip -> [multicast_if: ip]
          end

        [vuelos: [strategy: Cluster.Strategy.Gossip, config: config]]
    end
  end
end
