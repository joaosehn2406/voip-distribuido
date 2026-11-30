using System.Net;
using System.Net.Http.Json;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using AudioRelay;

namespace AudioRelay.Tests;

/// <summary>Sessões do nó de mídia: slots de 4 portas, idempotência, nó cheio, liberação e inatividade.</summary>
public sealed class MediaNodeTests : IDisposable
{
    // Cada teste usa uma faixa própria (os testes rodam em paralelo)
    private static int _nextBase = 46000 + Environment.ProcessId % 50 * 200;

    private readonly NodeOptions _o;
    private readonly SessionManager _sessions;

    public MediaNodeTests()
    {
        var b = Interlocked.Add(ref _nextBase, 20) - 20;
        _o = new NodeOptions
        {
            NodeId = "media-test",
            Bind = IPAddress.Loopback,
            PortMin = b,
            PortMax = b + 11,                     // 12 portas = 3 chamadas
            IdleTimeout = TimeSpan.FromMilliseconds(400),
        };
        _sessions = new SessionManager(_o, _ => { });
    }

    public void Dispose() => _sessions.Dispose();

    [Fact]
    public void Allocates_four_port_slots_inside_the_range()
    {
        var a = _sessions.Allocate("c1")!;
        var b = _sessions.Allocate("c2")!;

        Assert.Equal((_o.PortMin, _o.PortMin + 2), (a.PortA, a.PortB));
        Assert.Equal((_o.PortMin + 4, _o.PortMin + 6), (b.PortA, b.PortB));
        Assert.Equal(12 - 8, _sessions.FreePorts);
    }

    [Fact]
    public void Same_call_gets_the_same_session()
    {
        var first = _sessions.Allocate("c1")!;
        var again = _sessions.Allocate("c1")!;

        Assert.True(first.Created);
        Assert.False(again.Created);
        Assert.Equal(first.PortA, again.PortA);
        Assert.Equal(1, _sessions.ActiveSessions);
    }

    [Fact]
    public void Full_node_refuses_and_a_release_frees_the_slot()
    {
        for (var i = 0; i < 3; i++) Assert.NotNull(_sessions.Allocate($"c{i}"));
        Assert.Null(_sessions.Allocate("c3"));
        Assert.Equal(0, _sessions.FreePorts);

        Assert.True(_sessions.Release("c1", "teste"));
        Assert.False(_sessions.Release("c1", "teste"));   // idempotente
        var reused = _sessions.Allocate("c3")!;
        Assert.Equal(_o.PortMin + 4, reused.PortA);        // reaproveita o slot do c1
    }

    [Fact]
    public async Task Idle_sessions_are_reaped_but_active_ones_stay()
    {
        var quiet = _sessions.Allocate("quiet")!;
        var talking = _sessions.Allocate("talking")!;
        using var phone = new UdpClient(new IPEndPoint(IPAddress.Loopback, 0));

        for (var i = 0; i < 6; i++)
        {
            await phone.SendAsync(new byte[] { 1 }, new IPEndPoint(IPAddress.Loopback, talking.PortA));
            await Task.Delay(100);
        }

        Assert.Equal(["quiet"], _sessions.ReapIdle());
        Assert.Equal(1, _sessions.ActiveSessions);
        Assert.Equal(quiet.PortA, _sessions.Allocate("next")!.PortA); // porta do 'quiet' voltou a ficar livre
    }

    [Fact]
    public void Changed_fires_on_allocation_and_release()
    {
        var changes = 0;
        _sessions.Changed += () => changes++;
        _sessions.Allocate("c1");
        _sessions.Allocate("c1");     // já existia: não muda nada
        _sessions.Release("c1", "teste");
        Assert.Equal(2, changes);
    }

    [Fact]
    public void Api_maps_routes_and_status_codes()
    {
        var api = new ControlApi("media-test", "10.0.0.5", _sessions);

        Assert.Equal(201, api.Handle("PUT", "/sessions/call-1").Code);
        Assert.Equal(200, api.Handle("PUT", "/sessions/call-1").Code);
        Assert.Equal(400, api.Handle("PUT", "/sessions/bad%20id").Code);
        Assert.Equal(204, api.Handle("DELETE", "/sessions/call-1").Code);
        Assert.Equal(204, api.Handle("DELETE", "/sessions/call-1").Code);
        Assert.Equal(200, api.Handle("GET", "/health").Code);
        Assert.Equal(404, api.Handle("GET", "/nada").Code);

        for (var i = 0; i < 3; i++) api.Handle("PUT", $"/sessions/x{i}");
        Assert.Equal(503, api.Handle("PUT", "/sessions/x3").Code);
    }

    [Fact]
    public void Late_put_past_the_deadline_is_refused_without_allocating()
    {
        var now = DateTimeOffset.FromUnixTimeMilliseconds(1_800_000_000_000);
        var api = new ControlApi("media-test", "10.0.0.5", _sessions, () => now);
        Dictionary<string, string> Deadline(long ms) => new() { [ControlApi.DeadlineHeader] = ms.ToString() };

        Assert.Equal(410, api.Handle("PUT", "/sessions/late", Deadline(now.ToUnixTimeMilliseconds() - 1)).Code);
        Assert.Equal(0, _sessions.ActiveSessions);
        Assert.Equal(201, api.Handle("PUT", "/sessions/on-time", Deadline(now.ToUnixTimeMilliseconds() + 2000)).Code);
    }

    [Fact]
    public void Delete_before_put_leaves_a_mark_and_the_late_put_does_not_open_a_session()
    {
        var api = new ControlApi("media-test", "10.0.0.5", _sessions);

        // A Central desistiu (sem resposta a tempo) e cancelou; o PUT original chega depois, ainda no prazo
        Assert.Equal(204, api.Handle("DELETE", "/sessions/ambigua").Code);
        Assert.Equal(410, api.Handle("PUT", "/sessions/ambigua").Code);
        Assert.Equal(0, _sessions.ActiveSessions);

        // Chamada encerrada também não reabre com um PUT repetido/atrasado
        Assert.Equal(201, api.Handle("PUT", "/sessions/encerrada").Code);
        Assert.Equal(204, api.Handle("DELETE", "/sessions/encerrada").Code);
        Assert.Equal(410, api.Handle("PUT", "/sessions/encerrada").Code);
        Assert.Equal(0, _sessions.ActiveSessions);
        Assert.Equal(12, _sessions.FreePorts);
    }

    [Fact]
    public async Task Http_roundtrip_returns_host_and_ports()
    {
        using var server = new ControlServer(IPAddress.Loopback, 0, new ControlApi("media-test", "10.0.0.5", _sessions).Handle);
        using var cts = new CancellationTokenSource();
        server.Start(cts.Token);
        using var http = new HttpClient { BaseAddress = new Uri($"http://127.0.0.1:{server.Port}/") };

        using var put = await http.PutAsync("sessions/call-20261124-abc", null);
        Assert.Equal(HttpStatusCode.Created, put.StatusCode);
        var body = await put.Content.ReadFromJsonAsync<JsonElement>();
        Assert.Equal("media-test", body.GetProperty("node").GetString());
        Assert.Equal("10.0.0.5", body.GetProperty("host").GetString());
        Assert.Equal(_o.PortMin, body.GetProperty("portA").GetInt32());
        Assert.Equal(_o.PortMin + 2, body.GetProperty("portB").GetInt32());

        // Corpo enviado à toa também funciona (é lido e descartado)
        using var withBody = await http.PutAsync("sessions/call-2", new StringContent("{\"x\":1}", Encoding.UTF8, "application/json"));
        Assert.Equal(HttpStatusCode.Created, withBody.StatusCode);

        using var del = await http.DeleteAsync("sessions/call-20261124-abc");
        Assert.Equal(HttpStatusCode.NoContent, del.StatusCode);
        Assert.Equal(1, _sessions.ActiveSessions);
    }
}
