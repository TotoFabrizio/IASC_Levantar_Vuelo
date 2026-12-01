# TP Levantar Vuelo

## Arquitectura

Elegimos el modelo de actores porque los actores son procesos totalmente independientes entre sí, que no comparten memoria, así que no tenemos los problemas de concurrencia propios de la memoria compartida.

Además, como cada actor atiende un mensaje por vez, resolvemos el problema de que dos personas compren el mismo asiento al mismo tiempo sin usar transacciones ni locks.

Priorizamos la disponibilidad y la tolerancia a la partición. La tolerancia a la partición no estaba en discusión, porque se trata de un dominio distribuido.

Entre disponibilidad y consistencia elegimos disponibilidad: consideramos que poder responder a las peticiones es más importante que evitar sobrevender vuelos o perder ciertos registros cuando se resuelven los conflictos.

Los datos solo los modifica el proceso al que pertenecen: el proceso de un vuelo es el único que puede cambiar su estado.

Después, ese estado se replica de forma optimista al resto de los nodos. Lo hicimos así para responderles rápido a los usuarios, a costa de que el estado no sea consistente entre todos los nodos de forma inmediata.

El estado está replicado en todos los nodos, lo que hace que el sistema sea resiliente a las caídas. A su vez, esto trae problemas de consistencia, ya que las réplicas podrían no llegar a todos los nodos en el mismo momento.

Para replicar elegimos un broadcast de tipo *gossip*: el nodo dueño del proceso le envía el estado a algunos nodos elegidos al azar (dos, por defecto) y cada nodo que recibe una versión nueva se la reenvía a otros nodos al azar. Si la versión ya la tenía, no la reenvía, así que la difusión se corta sola. No garantiza que el mensaje les llegue a todos los nodos, pero reparte el trabajo de replicar entre los nodos en vez de cargárselo todo al dueño. Si un nodo se queda sin un mensaje, el próximo mensaje sobre el mismo proceso le lleva todos los cambios, porque cada réplica envía el estado completo. Lo decidimos así porque, como dijimos antes, en este sistema consideramos más importante la disponibilidad que la consistencia.

Los conflictos que pueden aparecer cuando dos clusters se vuelven a conectar se resuelven conservando el estado que se actualizó más recientemente, usando la fecha y hora como referencia y, en el caso de que se presentara un empate, se desempata por el nodo.

No es necesariamente la solución óptima: los relojes de los nodos pueden diferir por problemas de sincronización, o dar saltos al sincronizarse por NTP. Aun así, consideramos que para este requerimiento era una solución sencilla de implementar y que resolvía el problema.

Ante la caída de un nodo, Horde la detecta y reinicia sus procesos en otros nodos. Al iniciarse, estos procesos recuperan su estado desde los stores (`Agent`). Lo verificamos en `test/distribuido_test.exs`, que levanta dos nodos reales, mata de golpe el nodo donde vive un vuelo y comprueba que el otro nodo lo restaura sin perder reservas.

Cuando un nodo se recupera, se conecta al cluster, Horde le traslada los procesos que le corresponden según la distribución y el nodo les pide a los demás sus estados para armar el propio. De eso se ocupan los procesos sincronizadores (`Sync`): cada vez que un nodo se conecta, intercambian su estado y resuelven los conflictos, si los hubiera.

Para distribuir los procesos con Horde elegimos `Horde.UniformDistribution`, que reparte los procesos de forma uniforme entre los nodos disponibles.

La preferimos por sobre `Horde.UniformQuorumDistribution` porque, con quórum, si en un cluster de dos nodos se cae uno, el que queda no tiene mayoría y no puede operar. Nuevamente, esta decisión concuerda con priorizar la disponibilidad por sobre la consistencia. `test/distribuido_test.exs` usa justamente un cluster de dos nodos.

## Modelo

Para modelar el dominio representamos el vuelo como la entidad central, que guarda toda su información: el avión, los asientos, la fecha de salida, la fecha de fin de la oferta, su estado y el motivo de cierre, entre otros datos.

Como piden los requerimientos, reservar un vuelo no descuenta asientos: los asientos se descuentan cuando se eligen. Al elegirlos puede pasar que no haya suficientes; ese error no bloquea la reserva y permite volver a intentar la elección.

Los vuelos se cierran por dos motivos: porque terminó la oferta o porque se vendieron todos los asientos. En los dos casos les notificamos a todos los usuarios que reservaron que el vuelo se cerró: a los que eligieron asientos, que su compra sigue confirmada, y a los que no, que su reserva fue cancelada.

Si a un usuario no le importa qué asientos le tocan, igual tiene que elegir los tipos de asiento.

Las alertas guardan toda la información necesaria para avisarle al usuario que hay disponible un vuelo que coincide con su búsqueda. La coincidencia se verifica en dos momentos: cuando se crea la alerta, para ver si ya existe un vuelo que coincida, y cuando se crea un vuelo, para ver si coincide con alguna de las alertas existentes.

Estos comportamientos están cubiertos en `test/vuelo_test.exs` (incluido el escenario A/B/C del enunciado) y en `test/alerta_test.exs`.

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

El usuario interactúa con 7 componentes: `Vuelo`, `VueloStore`, `VueloDynamicSupervisor`, `Alerta`, `AlertaStore`, `AlertaDynamicSupervisor` y `Monitor`.

`VueloDynamicSupervisor` y `AlertaDynamicSupervisor` no son supervisores propiamente dichos, ya que la supervisión la hace el supervisor de Horde: son módulos que se usan para crear o eliminar los procesos que les corresponden. Los stores se utilizan principalmente para consultar los vuelos y alertas existentes. `Monitor` se utiliza para consultar el estado de un nodo o de todo el cluster. `Vuelo` se utiliza para el resto de las interacciones con un vuelo, como reservarlo y elegir asientos, y `Alerta` para consultar una alerta.

También hay otros componentes que los usuarios no utilizan directamente, como los procesos de sincronización.

Toda la comunicación se hace con el intercambio de mensajes propio de OTP. Las réplicas se difunden por gossip (`IASC.Gossip`), con `:erpc.multicast` hacia unos pocos nodos elegidos al azar, mientras que los borrados de vuelos y alertas (`:erpc.multicast`) y las consultas del monitor (`:erpc.multicall`) van a todos los nodos. No hay reintentos ni confirmación de entrega, ya que, aunque existan problemas de red, como cada mensaje lleva todo el estado del proceso, eventualmente se llegará a un estado consistente.

Si aun así un nodo no recibiera una réplica mientras los nodos siguen conectados (porque se perdió el mensaje o porque el gossip no llegó a elegirlo), la diferencia se corrige recién con la próxima modificación de ese vuelo o alerta (que replica el estado completo) o cuando el nodo se reconecte, ya que los procesos sincronizadores solo actúan cuando un nodo se conecta al cluster.

```mermaid
flowchart LR
  C[Cliente] -->|create_vuelo / create_alerta| DS[DynamicSupervisors]
  DS -->|start_child| HS[HordeSupervisor]
  HS -->|inicia y reinicia| V[Vuelo / Alerta]
  C -->|GenServer.call vía HordeRegistry| V
  C -->|consultas| ST[Stores locales]
  V -->|put| ST
  V -->|"gossip (:erpc.multicast)"| SR[Stores de otros nodos]
  V -->|vuelo_nuevo / vuelo_cerrado| N[Notificador]
  N -->|by_vuelo / by_alerta| ST
  V -->|evento| M[Monitor]
  SY[Sync] -->|":erpc.call export"| SR
  NO[NodeObserver] -->|set_members| HS
  LC[libcluster] -->|conecta nodos| NO
```

## Monitoreo

El sistema cuenta con un monitoreo sencillo que registra métricas de los eventos que elegimos: reservas, compras, rechazos, consultas y alertas creadas. El monitor guarda estas métricas y las informa cuando se las consulta, tanto las de un nodo (`IASC.Monitor.stats/0`) como las de todo el cluster (`IASC.Monitor.stats_cluster/0`).

El intervalo de medición y el umbral a partir del cual consideramos que hay un pico de demanda se configuran en el propio monitor. Si un nodo llega a un pico, emite un warning, pero no escala de forma automática: el escalado es manual, con los comandos de la sección "Escalar manualmente".

## Escenarios de falla

| Escenario | Qué pasa | ¿Se pierde algo? |
|---|---|---|
| Se cae el proceso de un vuelo o alerta | El supervisor lo reinicia en el mismo nodo y recupera su estado del store | No |
| Se cae un nodo | Horde reinicia sus procesos en los nodos que quedan, que leen el estado de sus stores | Solo los cambios cuya réplica no llegó antes de la caída |
| Se cae un nodo menos de 300 ms después de crear un vuelo | Los demás nodos todavía no saben que el proceso existía y no lo reinician | El proceso; los datos quedan en los stores si llegó la réplica |
| Un nodo no recibe una réplica con los nodos conectados (se perdió el mensaje o el gossip no lo eligió) | Ese nodo queda desactualizado | No, si después hay otra modificación o una reconexión; sí, si antes se cae el nodo dueño y Horde reinicia el proceso en ese nodo |
| Partición de red | Cada parte sigue operando con su propia copia del vuelo; se puede vender el mismo asiento en las dos | Al reconectarse se conserva la versión más reciente del vuelo completo: se pierden las reservas y compras hechas del otro lado |

## Decisiones del equipo

El enunciado pide que las alertas se comparen por fecha y/o mes. Nosotros consideramos que era más lógico que coincidieran por fecha o por mes, ya que no tenía sentido pedir que coincidieran por fecha y por mes simultáneamente, porque uno es más restrictivo que el otro.

En cuanto a las fechas de las alertas, se comparan con las de los vuelos únicamente por la fecha en sí e ignoran por completo el horario.

Decidimos hacer las notificaciones a través del `Logger`. Entendemos que es bastante restrictivo, pero consideramos que para esta primera aproximación loggear las notificaciones por las alertas es suficiente.

Al publicar un vuelo, los tipos de asiento que la aerolínea no informa quedan con 0 asientos disponibles. Al elegir asientos, en cambio, el pedido incluye solo los tipos que la persona quiere, con cantidades mayores a 0, por lo que siempre hay que elegir explícitamente los tipos y las cantidades de asientos. En el caso de que al usuario no le interesen los asientos, tendrá que seleccionarlos de forma manual.

En cuanto a las alertas, decidimos agregar una instancia extra de comparación contra los vuelos: cuando se crea la alerta, se verifica si coincide con un vuelo activo ya existente.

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

# Reservar (sin asiento; se puede sobrevender)
{:ok, reserva_id} = Vuelos.Vuelo.reservar(id, "Pedro")

# Elegir asientos -> confirma la compra (o error para volver a elegir)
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
