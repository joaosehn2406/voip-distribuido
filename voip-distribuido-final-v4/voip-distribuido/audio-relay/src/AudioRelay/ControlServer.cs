using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace AudioRelay;

/// <summary>
/// Rotas da API de controle do nó. Separadas do transporte HTTP para dar para testar sem socket.
///   PUT    /sessions/{callId}  abre (ou devolve) a sessão: 201 / 200 com host e portas; 503 sem portas livres;
///                              410 se o pedido chegou depois do X-Request-Deadline (a Central já desistiu dele)
///   DELETE /sessions/{callId}  libera (idempotente): 204
///   GET    /health             200
///   GET    /stats              portas livres e sessões
/// </summary>
public sealed partial class ControlApi(
    string nodeId, string host, SessionManager sessions, Func<DateTimeOffset>? clock = null, Action<string>? log = null)
{
    /// <summary>Unix ms até quando a Central espera a resposta do PUT.</summary>
    public const string DeadlineHeader = "X-Request-Deadline";

    [GeneratedRegex(@"^[A-Za-z0-9._:-]{1,128}$")]
    private static partial Regex CallIdPattern();

    private readonly Func<DateTimeOffset> _clock = clock ?? (() => DateTimeOffset.UtcNow);

    public (int Code, object? Body) Handle(string method, string path) => Handle(method, path, null);

    public (int Code, object? Body) Handle(string method, string path, IReadOnlyDictionary<string, string>? headers)
    {
        if (path.StartsWith("/sessions/", StringComparison.Ordinal))
        {
            var callId = Uri.UnescapeDataString(path["/sessions/".Length..]);
            if (!CallIdPattern().IsMatch(callId)) return (400, new { error = "invalid_call_id" });

            switch (method)
            {
                case "PUT":
                    // Pedido que ficou parado (nó congelado, fila do TCP) e chegou depois de a Central desistir:
                    // abrir a sessão agora criaria uma sessão órfã. Mesma ideia da resposta tardia do ramal (F7).
                    if (headers is not null && headers.TryGetValue(DeadlineHeader, out var raw) &&
                        long.TryParse(raw, out var deadlineMs) && _clock().ToUnixTimeMilliseconds() is var nowMs && nowMs > deadlineMs)
                    {
                        log?.Invoke($"pedido de sessão {callId} recusado: chegou {nowMs - deadlineMs} ms depois do prazo " +
                                    "(a Central já desistiu dele; nada foi alocado)");
                        return (410, new { error = "deadline_exceeded", node = nodeId });
                    }
                    var a = sessions.Allocate(callId);
                    if (a is { Released: true })
                    {
                        log?.Invoke($"pedido de sessão {callId} recusado: a chamada já foi liberada/cancelada neste nó " +
                                    "(DELETE chegou antes; nada foi alocado)");
                        return (410, new { error = "session_released", node = nodeId });
                    }
                    return a is null
                        ? (503, new { error = "no_free_ports", node = nodeId })
                        : (a.Created ? 201 : 200, new { callId, node = nodeId, host, portA = a.PortA, portB = a.PortB });
                case "DELETE":
                    sessions.Release(callId, "DELETE da Central");
                    return (204, null);
                default:
                    return (405, new { error = "method_not_allowed" });
            }
        }

        if (method != "GET") return (405, new { error = "method_not_allowed" });
        return path switch
        {
            "/health" => (200, new { status = "ok", node = nodeId, freePorts = sessions.FreePorts }),
            "/stats" => (200, new { node = nodeId, host, stats = sessions.Stats() }),
            _ => (404, new { error = "not_found" }),
        };
    }
}

/// <summary>
/// HTTP/1.1 mínimo sobre TcpListener (uma requisição por conexão): o nó não precisa do ASP.NET para
/// quatro rotas. O corpo da requisição é ignorado (nenhuma rota usa), mas é lido para a conexão fechar limpa.
/// </summary>
public sealed class ControlServer(
    IPAddress bind, int port, Func<string, string, IReadOnlyDictionary<string, string>, (int Code, object? Body)> handler)
    : IDisposable
{
    private const int MaxHeaderBytes = 8192;
    private readonly TcpListener _listener = new(bind, port);

    public int Port => ((IPEndPoint)_listener.LocalEndpoint).Port;

    public void Start(CancellationToken ct)
    {
        _listener.Start();
        _ = Task.Run(() => AcceptLoopAsync(ct), CancellationToken.None);
    }

    private async Task AcceptLoopAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            TcpClient client;
            try { client = await _listener.AcceptTcpClientAsync(ct); }
            catch (OperationCanceledException) { return; }
            catch (ObjectDisposedException) { return; }
            catch (SocketException) { continue; }
            _ = Task.Run(() => HandleAsync(client), CancellationToken.None);
        }
    }

    private async Task HandleAsync(TcpClient client)
    {
        using (client)
        using (var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5)))
        {
            try
            {
                var stream = client.GetStream();
                var (method, path, headers, contentLength, extra) = await ReadHeadAsync(stream, timeout.Token);
                for (var left = contentLength - extra; left > 0;)
                {
                    var skip = new byte[Math.Min(left, 4096)];
                    var n = await stream.ReadAsync(skip, timeout.Token);
                    if (n == 0) break;
                    left -= n;
                }

                var (code, body) = method is null ? (400, (object?)new { error = "bad_request" }) : handler(method, path, headers);
                var json = body is null ? [] : JsonSerializer.SerializeToUtf8Bytes(body);
                var head = Encoding.ASCII.GetBytes(
                    $"HTTP/1.1 {code} {Reason(code)}\r\n" +
                    (body is null ? "" : "Content-Type: application/json\r\n") +
                    $"Content-Length: {json.Length}\r\nConnection: close\r\n\r\n");
                await stream.WriteAsync(head, timeout.Token);
                if (json.Length > 0) await stream.WriteAsync(json, timeout.Token);
            }
            catch (Exception ex) when (ex is IOException or SocketException or OperationCanceledException) { }
        }
    }

    /// <summary>Lê até o fim dos cabeçalhos. extra = bytes do corpo que vieram junto.</summary>
    private static async Task<(string? Method, string Path, IReadOnlyDictionary<string, string> Headers, int ContentLength, int Extra)>
        ReadHeadAsync(NetworkStream stream, CancellationToken ct)
    {
        var none = new Dictionary<string, string>();
        var buf = new byte[MaxHeaderBytes];
        var len = 0;
        while (len < buf.Length)
        {
            var n = await stream.ReadAsync(buf.AsMemory(len), ct);
            if (n == 0) break;
            len += n;
            var text = Encoding.ASCII.GetString(buf, 0, len);
            var end = text.IndexOf("\r\n\r\n", StringComparison.Ordinal);
            if (end < 0) continue;

            var lines = text[..end].Split("\r\n");
            var first = lines[0].Split(' ');
            if (first.Length < 3) return (null, "", none, 0, 0);
            var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (var pair in lines.Skip(1).Select(l => l.Split(':', 2)).Where(p => p.Length == 2))
                headers[pair[0].Trim()] = pair[1].Trim();
            var contentLength = headers.TryGetValue("Content-Length", out var cl) && int.TryParse(cl, out var v) ? v : 0;
            return (first[0].ToUpperInvariant(), first[1].Split('?')[0], headers, contentLength, len - (end + 4));
        }
        return (null, "", none, 0, 0);
    }

    private static string Reason(int code) => code switch
    {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        410 => "Gone",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        503 => "Service Unavailable",
        _ => "Unknown",
    };

    public void Dispose() => _listener.Stop();
}
