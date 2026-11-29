# TP Levantar Vuelo

## Arquitectura

Se decidió utilizar el modelo de actores ya que, como los actores son procesos totalmente independientes unos de otros, no tenemos problemas de concurrencia en lo que sería la memoria compartida. Además, se eligió el modelo de actores ya que, como los actores atienden de a un mensaje por vez, resolvemos el problema de que dos personas compren asientos a la vez sin el uso de transacciones o locks.

Se decidió darle prioridad a los aspectos de disponibilidad y tolerancia a la partición; esta última no entraba en la discusión por el hecho de tratarse de un dominio distribuido, pero elegimos disponibilidad sobre consistencia ya que consideramos que poder responder a las peticiones era más importante que evitar sobrevender vuelos o perder ciertos registros cuando se resolvieran los conflictos.

Los datos son únicamente manipulados por los procesos a los que les pertenecen, es decir, el proceso que corresponde a un vuelo va a ser el único que va a poder modificar su estado. Luego, el estado es replicado de forma optimista al resto de los nodos; esto se realizó de esta manera con el objetivo de responderles a los usuarios de forma rápida, a costa de que el estado no sea consistente entre todos los nodos de forma inmediata.

Los conflictos que podrían llegar a presentarse cuando dos clusters se conectan entre sí se resuelven manteniendo aquel estado que fue actualizado más recientemente, utilizando fecha y hora como referencia. Si bien esto no es necesariamente lo más óptimo, teniendo en cuenta que los relojes pueden diferir debido a temas de sincronización o pueden dar saltos debido a las sincronizaciones por el protocolo NTP, consideramos que para este requerimiento era una solución sencilla de implementar y que resolvía el problema en este caso.

Ante la caída de un nodo, Horde la detecta y reinicia los procesos en otros nodos. Cuando estos procesos son iniciados, recuperan su estado desde los agents. Cuando se recupera un nodo, el mismo se conectará al cluster, los procesos que le pertenecían se iniciarán en él y les pedirá a los nodos del cluster que le pasen sus estados con el objetivo de armar el propio. Para ello existen procesos sincronizadores que se ocupan de que, cada vez que un nodo se conecta, se comuniquen su estado entre ellos y se resuelvan los conflictos, si es que existieran.

## Árbol de supervisión

```mermaid
  graph TD
    root["IascHordeExample.Supervisor<br/>one_for_one"]
    root --> reg["IASC.HordeRegistry"]
    root --> vs["Vuelos.VueloStore (Agent)"]
    root --> as["Alertas.AlertaStore (Agent)"]
    root --> vsync["Vuelos.Sync"]
    root --> async["Alertas.Sync"]
    root --> notif["Notificador.Notificador"]
    root --> mon["IASC.Monitor"]
    root --> hsup["IASC.HordeSupervisor<br/>Horde.DynamicSupervisor"]
    root --> nosup["IASC.NodeObserver.Supervisor"]
    root --> cl["IASC.ClusterSupervisor (libcluster)"]
    hsup --> vuelo["Vuelos.Vuelo × N (transient)"]
    hsup --> alerta["Alertas.Alerta × N (transient)"]
    nosup --> obs["IASC.NodeObserver"]
    cl --> top["Topología :vuelos<br/>Gossip / LocalEpmd"]
```

## Componentes

El sistema cuenta con 7 componentes con los cuales podremos interactuar. Ellos son: `Vuelo`, `VueloStore`, `VueloDynamicSupervisor`, `Alerta`, `AlertaStore`, `AlertaDynamicSupervisor` y `Monitor`.

`VueloDynamicSupervisor` y `AlertaDynamicSupervisor` no son supervisores propiamente dichos, ya que la supervisión la hace el supervisor de Horde: son módulos que se usan para crear o eliminar los procesos que les corresponden. Los stores se utilizan principalmente para consultar los vuelos y alertas existentes. `Monitor` se utiliza para consultar el estado de un nodo o de todo el cluster. `Vuelo` se utiliza para el resto de las interacciones con un vuelo, como reservarlo y elegir asientos, y `Alerta` para consultar una alerta.

También contamos con otros componentes que no serán utilizados por los usuarios, como los procesos de sincronización.

La comunicación se realiza completamente a través del intercambio de mensajes propios de OTP, utilizando `:erpc.multicast` o `:erpc.multicall` para realizar el broadcast al resto de los nodos. En esta etapa del proyecto el broadcast es *best-effort* (sin reintentos ni confirmación de entrega), ya que suponemos que no tendremos problemas de red y que todos los mensajes van a llegar. Si aun así se perdiera un mensaje de réplica mientras los nodos siguen conectados, la diferencia se corrige recién con la próxima modificación de ese vuelo o alerta (que replica el estado completo) o cuando el nodo se reconecte, ya que los procesos sincronizadores solo actúan cuando un nodo se conecta al cluster.

## Cómo iniciar la app con Docker

```bash
  # Levantar la app
  docker compose up --build --scale app=3

  # Conectarse a la app
  docker compose exec app bin/iasc_elixir_horde_minimal_example remote

  # Conectarse a una réplica en particular (por defecto se usa la 1)
  docker compose exec --index 2 app bin/iasc_elixir_horde_minimal_example remote
```

### Escalar manualmente

```bash
# Escalar hacia arriba desde los 3 nodos iniciales
docker compose up -d --no-recreate --scale app=5

# Escalar hacia abajo desde los 5 nodos del escalado
docker compose up -d --no-recreate --scale app=2
```

## Cómo iniciar la app sin Docker

Abrir una terminal por nodo y ejecutar en cada una un script distinto (`node_1.sh`, `node_2.sh`, `node_3.sh`). Todos usan la misma cookie, y los nodos se descubren y se conectan solos con libcluster: en Windows con `LocalEpmd` y en Linux/macOS con `Gossip`.

Para inspeccionar el cluster, `observer_node.sh` levanta un nodo oculto sin la app. Desde ese nodo hay que conectarse a alguno de los nodos (por ejemplo `Node.connect(:"node1@<host>")`) y luego ejecutar `:observer.start()`.

## Correr los tests

```bash
  mix test
```

## Ejemplos de comandos

```elixir
{:ok, id, _pid} = Vuelos.VueloDynamicSupervisor.create_vuelo(%{
  aircraft_type: "A320", origin: "EZE", destination: "MAD",
  departure_at: DateTime.utc_now() |> DateTime.add(30, :day),
  offer_expires_at: DateTime.utc_now() |> DateTime.add(7, :day),
  seats: %{ventana: 60, pasillo: 60, entre_asientos: 60}
})

Vuelos.Vuelo.get(id)

#reservar (sin asiento; se puede sobrevender)
{:ok, reserva_id} = Vuelos.Vuelo.reservar(id, "Pedro")

#elegir asientos -> confirma la compra (o error para volver a elegir)
Vuelos.Vuelo.elegir_asientos(id, reserva_id, %{ventana: 2, pasillo: 1})

Vuelos.Vuelo.get_reserva(id, reserva_id)

# Vuelos con la oferta abierta
Vuelos.VueloStore.with_active_offer()

# Alerta por fecha y alerta por mes
{:ok, alerta_id, _pid} = Alertas.AlertaDynamicSupervisor.create_alerta(DateTime.utc_now() |> DateTime.add(30, :day), nil, "EZE", "MAD", "Matias")

Alertas.AlertaDynamicSupervisor.create_alerta(nil, 12, "EZE", "MAD", "Pedro")

Alertas.Alerta.get(alerta_id)

Alertas.AlertaStore.by_persona("Pedro")

IASC.Monitor.stats_cluster()
```
