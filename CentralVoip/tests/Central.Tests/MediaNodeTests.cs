using System.Net;
using System.Text;
using Amazon.DynamoDBv2.Model;
using Central.Api.Config;
using Central.Api.Media;
using Microsoft.Extensions.Logging.Abstractions;
using Xunit;

namespace Central.Tests;

/// <summary>Escolha do nó de mídia pelo heartbeat (Scan em media-nodes) e alocação da sessão com fallback.</summary>
public class MediaNodeTests
{
    private static readonly DateTimeOffset Now = DateTimeOffset.FromUnixTimeSeconds(1_800_000_000);
    private static long Ago(int seconds) => Now.ToUnixTimeSeconds() - seconds;

    private static MediaNode Node(string id, int free, int beatAgo = 1) =>
        new(id, "10.20.1." + id[^1], $"http://{id}:10000", free, 40, Ago(beatAgo));

    [Fact]
    public void Picks_the_node_with_most_free_ports_and_skips_dead_or_full_nodes()
    {
        var ranked = MediaNodeSelector.Rank(
        [
            Node("media-1", free: 12),
            Node("media-2", free: 36),
            Node("media-3", free: 40, beatAgo: 20),   // heartbeat velho: nó morto
            Node("media-4", free: 0),                  // cheio
            Node("media-5", free: 2),                  // não cabe uma chamada (4 portas)
        ], Now, TimeSpan.FromSeconds(15));

        Assert.Equal(["media-2", "media-1"], ranked.Select(n => n.NodeId));
    }

    [Fact]
    public void Ties_are_broken_by_node_name()
    {
        var ranked = MediaNodeSelector.Rank([Node("media-2", 40), Node("media-1", 40)], Now, TimeSpan.FromSeconds(15));
        Assert.Equal("media-1", ranked[0].NodeId);
    }

    [Fact]
    public void Parses_heartbeat_items_and_ignores_incomplete_ones()
    {
        var item = new Dictionary<string, AttributeValue>
        {
            ["node_id"] = new() { S = "media-1" },
            ["host"] = new() { S = "10.20.1.7" },
            ["control_url"] = new() { S = "http://10.20.1.7:10000" },
            ["free_ports"] = new() { N = "36" },
            ["total_ports"] = new() { N = "40" },
            ["last_heartbeat"] = new() { N = "1800000000" },
        };
        Assert.Equal(new MediaNode("media-1", "10.20.1.7", "http://10.20.1.7:10000", 36, 40, 1_800_000_000),
            DynamoMediaNodeDirectory.TryParse(item));

        item.Remove("control_url");
        Assert.Null(DynamoMediaNodeDirectory.TryParse(item));
    }

    // ---------- alocação ----------

    private sealed class FakeDirectory(params MediaNode[] nodes) : IMediaNodeDirectory
    {
        public Task<IReadOnlyList<MediaNode>> ScanAsync(CancellationToken ct) => Task.FromResult<IReadOnlyList<MediaNode>>(nodes);
    }

    /// <summary>Responde por host: "full" = 503, "down" = conexão recusada, outro = sessão aberta.</summary>
    private sealed class FakeNodes(Dictionary<string, string> behavior) : HttpMessageHandler, IHttpClientFactory
    {
        public readonly List<string> Calls = [];
        public readonly List<long> Deadlines = [];

        public HttpClient CreateClient(string name) => new(this, disposeHandler: false);

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage req, CancellationToken ct)
        {
            var host = req.RequestUri!.Host;
            lock (Calls)
            {
                Calls.Add($"{req.Method} {host}{req.RequestUri.AbsolutePath}");
                if (req.Headers.TryGetValues("X-Request-Deadline", out var d)) Deadlines.Add(long.Parse(d.Single()));
            }
            var mode = behavior.GetValueOrDefault(host, "ok");
            if (mode == "down") throw new HttpRequestException(HttpRequestError.ConnectionError, "Connection refused");
            if (mode == "slow" && req.Method == HttpMethod.Put) return SlowAsync(ct);
            if (req.Method == HttpMethod.Delete) return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NoContent));
            if (mode == "full") return Task.FromResult(new HttpResponseMessage(HttpStatusCode.ServiceUnavailable));
            var json = $"{{\"callId\":\"x\",\"node\":\"{host}\",\"host\":\"10.0.0.9\",\"portA\":10004,\"portB\":10006}}";
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.Created)
            {
                Content = new StringContent(json, Encoding.UTF8, "application/json"),
            });
        }
    }

    // Nó que recebe o PUT mas não responde a tempo (congelado, resposta perdida)
    private static async Task<HttpResponseMessage> SlowAsync(CancellationToken ct)
    {
        await Task.Delay(Timeout.Infinite, ct);
        throw new InvalidOperationException();
    }

    private static MediaNodeAudioRelay Relay(FakeNodes http, params MediaNode[] nodes) =>
        new(new FakeDirectory(nodes), http, new CentralOptions { AudioNodeStaleSeconds = 15 }, NullLogger<MediaNodeAudioRelay>.Instance);

    private static MediaNode Fresh(string id, int free) =>
        new(id, "10.20.1.1", $"http://{id}:10000", free, 40, DateTimeOffset.UtcNow.ToUnixTimeSeconds());

    [Fact]
    public async Task Allocates_on_the_best_node_and_saves_the_session()
    {
        var http = new FakeNodes([]);
        AudioEndpoint? saved = null;

        var ep = await Relay(http, Fresh("media-1", 8), Fresh("media-2", 40))
            .AllocateAsync("call-1", e => { saved = e; return Task.FromResult(true); }, CancellationToken.None);

        Assert.Equal(new AudioEndpoint("media-2", "http://media-2:10000", "10.0.0.9", 10004, 10006), ep);
        Assert.Equal(ep, saved);
        Assert.Equal(["PUT media-2/sessions/call-1"], http.Calls);
        // O PUT leva o prazo (~2 s à frente): o nó recusa se o pedido chegar depois disso
        var ahead = http.Deadlines.Single() - DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        Assert.InRange(ahead, 1000, 2100);
    }

    [Fact]
    public async Task Falls_back_to_the_next_node_when_the_best_is_full_or_down()
    {
        var http = new FakeNodes(new() { ["media-2"] = "full", ["media-3"] = "down" });

        var ep = await Relay(http, Fresh("media-1", 4), Fresh("media-2", 40), Fresh("media-3", 20))
            .AllocateAsync("call-1", _ => Task.FromResult(true), CancellationToken.None);

        Assert.Equal("media-1", ep.Node);
        Assert.Equal(["PUT media-2/sessions/call-1", "PUT media-3/sessions/call-1", "PUT media-1/sessions/call-1"], http.Calls);
    }

    [Fact]
    public async Task Fails_when_no_node_is_alive()
    {
        var dead = new MediaNode("media-1", "h", "http://media-1:10000", 40, 40, DateTimeOffset.UtcNow.ToUnixTimeSeconds() - 60);
        var ex = await Assert.ThrowsAsync<AudioUnavailableException>(() =>
            Relay(new FakeNodes([]), dead).AllocateAsync("call-1", _ => Task.FromResult(true), CancellationToken.None));
        Assert.Contains("Nenhum nó de mídia vivo", ex.Message);
    }

    [Fact]
    public async Task Releases_the_session_when_the_call_ended_while_allocating()
    {
        var http = new FakeNodes([]);
        await Assert.ThrowsAsync<AudioUnavailableException>(() =>
            Relay(http, Fresh("media-1", 40)).AllocateAsync("call-1", _ => Task.FromResult(false), CancellationToken.None));
        Assert.Equal(["PUT media-1/sessions/call-1", "DELETE media-1/sessions/call-1"], http.Calls);
    }

    [Fact]
    public void Heartbeat_from_the_future_does_not_keep_a_node_alive()
    {
        var future = new MediaNode("media-9", "h", "http://media-9:10000", 40, 40, Now.ToUnixTimeSeconds() + 3600);
        var ranked = MediaNodeSelector.Rank([future, Node("media-1", 8)], Now, TimeSpan.FromSeconds(15));
        Assert.Equal(["media-1"], ranked.Select(n => n.NodeId));
    }

    [Fact]
    public async Task Ambiguous_allocation_is_cancelled_on_the_node_that_did_not_answer()
    {
        // media-2 recebe o PUT e não responde em 2 s: pode ter alocado. A Central vai para o media-1 e manda
        // DELETE para o media-2, que deixa a marca lá (o PUT atrasado não reabre a sessão).
        var http = new FakeNodes(new() { ["media-2"] = "slow" });
        var ep = await Relay(http, Fresh("media-1", 8), Fresh("media-2", 40))
            .AllocateAsync("call-1", _ => Task.FromResult(true), CancellationToken.None);

        Assert.Equal("media-1", ep.Node);
        for (var i = 0; i < 50 && !http.Calls.Contains("DELETE media-2/sessions/call-1"); i++) await Task.Delay(20);
        Assert.Contains("DELETE media-2/sessions/call-1", http.Calls);
        Assert.DoesNotContain("DELETE media-1/sessions/call-1", http.Calls);
    }
}
