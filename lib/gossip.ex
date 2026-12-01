defmodule IASC.Gossip do
  @fanout 4

  def difundir(store, dato) do
    (IASC.NodeObserver.app_nodes() -- [node()])
    |> Enum.take_random(@fanout)
    |> :erpc.multicast(store, :recibir, [dato])
  end
end
