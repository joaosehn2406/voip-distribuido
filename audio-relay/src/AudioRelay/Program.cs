using System.Runtime.InteropServices;
using AudioRelay;

// Nó de mídia (media-1, media-2...): relay RTP/RTCP persistente, com uma faixa de portas UDP própria.
// A Central escolhe o nó pelo heartbeat na tabela media-nodes (o que tiver mais portas livres) e pede uma
// sessão por chamada (PUT /sessions/{callId}); no fim da chamada, DELETE. Sessão abandonada (Central caiu,
// DELETE perdido) é liberada sozinha depois de IDLE_TIMEOUT_SECONDS sem pacotes.

NodeOptions o;
try { o = NodeOptions.FromEnvironment(); }
catch (Exception ex) when (ex is ArgumentException or FormatException)
{
    Console.Error.WriteLine($"configuração inválida: {ex.Message}");
    return 2;
}

void Log(string msg) => Console.WriteLine($"{DateTime.UtcNow:O} [{o.NodeId}] {msg}");

var host = o.AdvertiseHost ?? NodeOptions.DetectHost();
var controlUrl = $"http://{host}:{o.ControlPort}";

using var stop = new CancellationTokenSource();
void OnSignal(PosixSignalContext ctx)
{
    ctx.Cancel = true;
    Log($"{ctx.Signal}: encerrando");
    stop.Cancel();
}
using var sigterm = PosixSignalRegistration.Create(PosixSignal.SIGTERM, OnSignal);
using var sigint = PosixSignalRegistration.Create(PosixSignal.SIGINT, OnSignal);

using var sessions = new SessionManager(o, Log);
using var control = new ControlServer(o.Bind, o.ControlPort, new ControlApi(o.NodeId, host, sessions, log: Log).Handle);
try { control.Start(stop.Token); }
catch (Exception ex)
{
    Log($"não consegui abrir a porta de controle TCP {o.ControlPort}: {ex.Message}");
    return 1;
}

Heartbeat? heartbeat = null;
var heartbeatTask = Task.CompletedTask;
if (o.HeartbeatInterval > TimeSpan.Zero)
{
    heartbeat = new Heartbeat(Heartbeat.CreateClient(o), o, host, controlUrl, sessions, Log);
    sessions.Changed += heartbeat.Poke;
    heartbeatTask = heartbeat.RunAsync(stop.Token);
}

Log($"nó no ar em {host}: UDP {o.PortMin}-{o.PortMax} ({o.Slots} chamadas, {o.TotalPorts} portas), " +
    $"controle em {controlUrl}, heartbeat " +
    (heartbeat is null ? "desligado" : $"a cada {o.HeartbeatInterval.TotalSeconds:0}s em {o.NodesTable}") +
    $", sessão sem áudio cai após {o.IdleTimeout.TotalSeconds:0}s");

while (!stop.IsCancellationRequested)
{
    try { await Task.Delay(1000, stop.Token); }
    catch (OperationCanceledException) { break; }
    sessions.ReapIdle();
}

await heartbeatTask;
if (heartbeat is not null) await heartbeat.RemoveAsync();
Log($"fim ({sessions.ActiveSessions} sessões abertas serão fechadas)");
return 0;
