using System.Net.Sockets;

namespace AudioRelay;

/// <summary>Resultado de uma alocação: para onde o chamador (A) e o destino (B) mandam o áudio.</summary>
/// <param name="Created">false = a sessão já existia (PUT repetido pela Central é idempotente).</param>
/// <param name="Released">true = esta chamada já foi liberada/cancelada aqui: o PUT é recusado (não reabre).</param>
public sealed record Allocation(string CallId, int PortA, int PortB, bool Created, bool Released = false);

/// <summary>
/// Sessões de áudio do nó. A faixa [PortMin, PortMax] é dividida em slots de 4 portas; cada chamada ocupa um
/// slot (perna A = base, base+1; perna B = base+2, base+3). O nó é a fonte da verdade das portas: a Central
/// só escolhe o nó (pelo heartbeat no DynamoDB) e pede a sessão aqui, então duas réplicas da Central nunca
/// recebem o mesmo slot.
/// </summary>
public sealed class SessionManager : IDisposable
{
    private sealed class Session
    {
        public required Relay Relay { get; init; }
        public required int Slot { get; init; }
        public required CancellationTokenSource Cts { get; init; }
        public required Task Pumps { get; init; }
        public DateTime CreatedAt { get; } = DateTime.UtcNow;
    }

    private readonly NodeOptions _o;
    private readonly Action<string> _log;
    private readonly object _gate = new();
    private readonly Dictionary<string, Session> _byCall = new(StringComparer.Ordinal);
    private readonly Session?[] _slots;

    // Marcas de chamadas já liberadas (inclusive DELETE que chegou ANTES do PUT): um PUT atrasado ou repetido
    // da mesma chamada não reabre a sessão. Mesma ideia do 'released' sem participantes no serviço de Ramal.
    private readonly Dictionary<string, DateTime> _released = new(StringComparer.Ordinal);
    public static readonly TimeSpan TombstoneTtl = TimeSpan.FromMinutes(10);

    public SessionManager(NodeOptions o, Action<string> log)
    {
        _o = o;
        _log = log;
        _slots = new Session?[o.Slots];
    }

    /// <summary>Disparado depois de cada alocação ou liberação (o heartbeat publica na hora).</summary>
    public event Action? Changed;

    public int ActiveSessions { get { lock (_gate) return _byCall.Count; } }

    public int FreePorts => (_o.Slots - ActiveSessions) * NodeOptions.PortsPerSession;

    /// <summary>Abre (ou devolve) a sessão da chamada. null = sem slot livre.</summary>
    public Allocation? Allocate(string callId)
    {
        Session? created = null;
        lock (_gate)
        {
            if (_byCall.TryGetValue(callId, out var existing))
                return new Allocation(callId, existing.Relay.PortA, existing.Relay.PortB, Created: false);
            if (_released.ContainsKey(callId))
                return new Allocation(callId, 0, 0, Created: false, Released: true);

            for (var slot = 0; slot < _slots.Length && created is null; slot++)
            {
                if (_slots[slot] is not null) continue;
                var portA = _o.PortMin + slot * NodeOptions.PortsPerSession;
                Relay relay;
                try { relay = new Relay(callId, _o.Bind, portA, portA + 2, _o.Relatch, _log); }
                catch (SocketException ex)
                {
                    // Porta ocupada por outro processo no host: pula o slot
                    _log($"slot {slot} (UDP {portA}-{portA + 3}) indisponível: {ex.Message}");
                    continue;
                }
                var cts = new CancellationTokenSource();
                created = new Session { Relay = relay, Slot = slot, Cts = cts, Pumps = relay.RunAsync(cts.Token) };
                _slots[slot] = created;
                _byCall[callId] = created;
            }
        }

        if (created is null) return null;
        _log($"sessão {callId} aberta no slot {created.Slot}: chamador -> UDP {created.Relay.PortA}, " +
             $"destino -> UDP {created.Relay.PortB} ({FreePorts} portas livres)");
        Changed?.Invoke();
        return new Allocation(callId, created.Relay.PortA, created.Relay.PortB, Created: true);
    }

    /// <summary>
    /// Idempotente: liberar uma sessão que não existe devolve false e não é erro. Em qualquer caso a chamada fica
    /// marcada como liberada: um PUT dela que chegue depois (atrasado na rede) é recusado.
    /// </summary>
    public bool Release(string callId, string reason)
    {
        Session? session;
        lock (_gate)
        {
            _released[callId] = DateTime.UtcNow;
            if (!_byCall.Remove(callId, out session)) return false;
            _slots[session.Slot] = null;
        }

        session.Cts.Cancel();
        session.Relay.Dispose();
        session.Cts.Dispose();
        _log($"sessão {callId} encerrada ({reason}); slot {session.Slot} livre ({FreePorts} portas livres)");
        Changed?.Invoke();
        return true;
    }

    /// <summary>Libera as sessões sem pacote há mais de IdleTimeout. Devolve os callIds liberados.</summary>
    public IReadOnlyList<string> ReapIdle()
    {
        List<string> idle;
        lock (_gate)
        {
            idle = _byCall.Where(kv => kv.Value.Relay.IdleFor > _o.IdleTimeout).Select(kv => kv.Key).ToList();
            var expired = DateTime.UtcNow - TombstoneTtl;
            foreach (var old in _released.Where(kv => kv.Value < expired).Select(kv => kv.Key).ToList()) _released.Remove(old);
        }
        foreach (var callId in idle)
            Release(callId, $"{_o.IdleTimeout.TotalSeconds:0}s sem áudio");
        return idle;
    }

    public object Stats()
    {
        List<object> sessions;
        lock (_gate)
            sessions = _byCall.Values.OrderBy(s => s.Slot).Select(s => (object)new
            {
                slot = s.Slot,
                createdAt = s.CreatedAt,
                relay = s.Relay.Stats(),
            }).ToList();

        return new
        {
            portMin = _o.PortMin,
            portMax = _o.PortMax,
            totalPorts = _o.TotalPorts,
            freePorts = FreePorts,
            activeSessions = sessions.Count,
            idleTimeoutSeconds = _o.IdleTimeout.TotalSeconds,
            sessions,
        };
    }

    public void Dispose()
    {
        List<string> all;
        lock (_gate) all = [.. _byCall.Keys];
        foreach (var callId in all) Release(callId, "nó encerrando");
    }
}
