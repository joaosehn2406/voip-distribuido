using Dapper;
using Npgsql;

namespace Central.Api.Data;

/// <summary>Criação idempotente do schema (banco exclusivo da Central).</summary>
public static class Schema
{
    private const string Sql = """
        CREATE TABLE IF NOT EXISTS extensions (
            number        text PRIMARY KEY,
            status        text NOT NULL DEFAULT 'available' CHECK (status IN ('available','busy')),
            current_call_id text,
            registered_at timestamptz NOT NULL DEFAULT now()
        );

        CREATE TABLE IF NOT EXISTS calls (
            call_id          text PRIMARY KEY,
            caller           text NOT NULL,
            callee           text NOT NULL,
            status           text NOT NULL CHECK (status IN ('requested','connecting','ringing','in_call','completed','failed')),
            outcome          text CHECK (outcome IN ('answered','missed','rejected')),
            failure_reason   text,
            media_session_id text,
            correlation_id   uuid NOT NULL,
            started_at       timestamptz NOT NULL,
            answered_at      timestamptz,
            ended_at         timestamptz,
            ring_deadline    timestamptz,
            updated_at       timestamptz NOT NULL DEFAULT now()
        );
        CREATE INDEX IF NOT EXISTS ix_calls_status ON calls (status, started_at);

        -- Áudio: sessão da chamada num nó de mídia (bancos antigos ganham as colunas aqui)
        ALTER TABLE calls ADD COLUMN IF NOT EXISTS audio          boolean NOT NULL DEFAULT false;
        ALTER TABLE calls ADD COLUMN IF NOT EXISTS audio_node     text;
        ALTER TABLE calls ADD COLUMN IF NOT EXISTS audio_node_url text;
        ALTER TABLE calls ADD COLUMN IF NOT EXISTS audio_host     text;
        ALTER TABLE calls ADD COLUMN IF NOT EXISTS audio_port_a   int;
        ALTER TABLE calls ADD COLUMN IF NOT EXISTS audio_port_b   int;

        -- Compensações que falharam (ramal ou nó de mídia fora do ar no fim da chamada): o sweep tenta de novo
        CREATE TABLE IF NOT EXISTS pending_releases (
            call_id         text NOT NULL,
            kind            text NOT NULL CHECK (kind IN ('ramal','audio')),
            target          text,
            attempts        int NOT NULL DEFAULT 0,
            next_attempt_at timestamptz NOT NULL DEFAULT now(),
            last_error      text,
            PRIMARY KEY (call_id, kind)
        );

        CREATE TABLE IF NOT EXISTS outbox (
            message_id   uuid PRIMARY KEY,
            type         text NOT NULL,
            body         text NOT NULL,
            created_at   timestamptz NOT NULL DEFAULT now(),
            published_at timestamptz,
            attempts     int NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS ix_outbox_pending ON outbox (created_at) WHERE published_at IS NULL;
        """;

    public static async Task EnsureAsync(NpgsqlDataSource ds, CancellationToken ct)
    {
        await using var conn = await ds.OpenConnectionAsync(ct);
        // Várias réplicas podem subir juntas: serializa a criação do schema.
        await conn.ExecuteAsync("SELECT pg_advisory_lock(727001)");
        try { await conn.ExecuteAsync(Sql); }
        finally { await conn.ExecuteAsync("SELECT pg_advisory_unlock(727001)"); }
    }
}
