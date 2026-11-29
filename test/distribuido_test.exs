defmodule DistribuidoTest do
  @moduledoc """
  "Si alguno de los nodos de nuestra aplicación se cae debemos asegurarnos poder
  restaurarlo a partir de los restantes (sin perder información sobre las reservas)."

  Levanta dos nodos reales con la aplicación (con `:peer`), los conecta, opera sobre un
  vuelo, mata de golpe el nodo donde vive el vuelo y verifica que el que queda lo
  restaura con todas sus reservas.

  El nodo de `mix test` no es distribuido: maneja los nodos por stdio
  (`connection: :standard_io`) y no forma parte del cluster.

  Se puede saltear con `mix test --exclude distribuido`.
  """
  use ExUnit.Case

  @moduletag :distribuido
  @moduletag timeout: 120_000

  @app :iasc_elixir_horde_minimal_example

  # El caso mínimo: con 2 nodos, el que queda tiene que poder restaurar todo solo.
  # (Con UniformQuorumDistribution esto fallaba: 1 de 2 no es mayoría.)
  @cantidad_nodos 2

  alias Vuelos.{Vuelo, VueloDynamicSupervisor, VueloStore}

  setup do
    # Cookie al azar: los nodos solo se conectan entre ellos, no con otros nodos que
    # estén corriendo en la máquina.
    cookie = String.to_charlist("test_" <> Base.encode16(:crypto.strong_rand_bytes(6)))

    nodos = for _ <- 1..@cantidad_nodos, do: levantar_nodo(cookie)
    on_exit(fn -> Enum.each(nodos, fn {peer, _} -> detener(peer) end) end)

    [{p1, _} | otros] = nodos
    for {_, n} <- otros, do: true = :peer.call(p1, Node, :connect, [n])

    # Espera a que Horde vea a todos los nodos como miembros del cluster
    for {peer, _} <- nodos do
      eventualmente(fn ->
        length(:peer.call(peer, Horde.Cluster, :members, [IASC.HordeSupervisor])) == @cantidad_nodos and
          length(:peer.call(peer, Horde.Cluster, :members, [IASC.HordeRegistry])) == @cantidad_nodos
      end)
    end

    %{nodos: Map.new(nodos, fn {peer, nodo} -> {nodo, peer} end)}
  end

  test "si se cae el nodo donde vive un vuelo, otro nodo lo restaura sin perder reservas",
       %{nodos: nodos} do
    [peer | _] = Map.values(nodos)

    {:ok, id, pid} =
      :peer.call(peer, VueloDynamicSupervisor, :create_vuelo, [
        %{
          aircraft_type: "A320",
          origin: "EZE",
          destination: "MAD",
          departure_at: DateTime.add(DateTime.utc_now(), 30, :day),
          offer_expires_at: DateTime.add(DateTime.utc_now(), 7, :day),
          seats: %{ventana: 1, pasillo: 1, entre_asientos: 0}
        }
      ])

    # Se opera desde el nodo donde vive el vuelo
    caido = node(pid)
    peer_caido = nodos[caido]
    vivos = Enum.reject(nodos, fn {n, _} -> n == caido end)
    [{_, peer_vivo} | _] = vivos
    sobrevivientes = Enum.map(vivos, fn {n, _} -> n end)

    {:ok, a} = :peer.call(peer_caido, Vuelo, :reservar, [id, "A"])
    {:ok, b} = :peer.call(peer_caido, Vuelo, :reservar, [id, "B"])
    {:ok, _} = :peer.call(peer_caido, Vuelo, :elegir_asientos, [id, b, %{ventana: 1}])

    # La réplica es optimista (después de contestar): espera a que llegue a los otros nodos
    for {_, peer} <- vivos do
      eventualmente(fn ->
        case :peer.call(peer, VueloStore, :get, [id]) do
          %{reservas: %{^b => %{estado: :confirmada}}} -> true
          _ -> false
        end
      end)
    end

    # Horde también es eventualmente consistente: cada nodo se entera de qué procesos hay
    # en el cluster por un CRDT que se sincroniza cada 300 ms. Espera a que los demás nodos
    # sepan que el proceso existe: si el nodo se cae antes (fracciones de segundo después
    # de crear el vuelo), nadie sabe que había que reiniciarlo.
    for {_, peer} <- vivos do
      eventualmente(fn ->
        :peer.call(peer, Vuelo, :whereis, [id]) == pid and
          :peer.call(peer, DeltaCrdt, :to_map, [:"Elixir.IASC.HordeSupervisor.Crdt"])
          |> Map.values()
          |> Enum.any?(&match?({_, _, ^pid}, &1))
      end)
    end

    # Se cae el nodo de golpe, sin apagado ordenado
    :peer.cast(peer_caido, :erlang, :halt, [])

    # Horde reinicia el vuelo en alguno de los nodos que quedan
    eventualmente(fn ->
      case :peer.call(peer_vivo, Vuelo, :whereis, [id]) do
        nuevo when is_pid(nuevo) -> node(nuevo) in sobrevivientes
        _ -> false
      end
    end)

    vuelo = :peer.call(peer_vivo, Vuelo, :get, [id])

    # No se perdió nada: la compra de B, el asiento descontado y la reserva de A
    assert vuelo.estado == :abierto
    assert vuelo.seats == %{ventana: 0, pasillo: 1, entre_asientos: 0}
    assert %{persona: "B", estado: :confirmada, asientos: %{ventana: 1}} = vuelo.reservas[b]
    assert %{persona: "A", estado: :pendiente} = vuelo.reservas[a]

    # Y el vuelo sigue funcionando: A puede terminar su compra
    assert {:ok, %{estado: :confirmada, asientos: %{pasillo: 1}}} =
             :peer.call(peer_vivo, Vuelo, :elegir_asientos, [id, a, %{pasillo: 1}])

    assert %{estado: :cerrado, motivo_cierre: :completo} = :peer.call(peer_vivo, Vuelo, :get, [id])
  end

  # --- Helpers ---

  defp levantar_nodo(cookie) do
    # Los paths de la app, sus dependencias y Elixir (los de OTP el nodo ya los tiene)
    otp = :code.root_dir()
    paths = for p <- :code.get_path(), not :lists.prefix(otp, p), do: p

    {:ok, peer, nodo} =
      :peer.start(%{
        name: :peer.random_name(~c"vuelos_test"),
        longnames: false,
        connection: :standard_io,
        args: [~c"-setcookie", cookie, ~c"-pa" | paths],
        env: [{~c"CLUSTER_STRATEGY", ~c"local"}]
      })

    {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [@app], 30_000)
    {peer, nodo}
  end

  defp detener(peer) do
    :peer.stop(peer)
  catch
    _, _ -> :ok
  end

  defp eventualmente(f, intentos \\ 100) do
    cond do
      intentar(f) -> :ok
      intentos > 0 -> Process.sleep(100) && eventualmente(f, intentos - 1)
      true -> flunk("no se cumplió la condición a tiempo")
    end
  end

  defp intentar(f) do
    f.()
  catch
    _, _ -> false
  end
end
