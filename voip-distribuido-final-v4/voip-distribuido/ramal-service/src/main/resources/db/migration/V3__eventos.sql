-- Este serviço também CONSOME o evento call.completed (tópico SNS chamadas-encerradas -> fila própria).

-- Inbox: cada messageId processado, gravado na MESMA transação do efeito (R1).
-- Repetição do mesmo messageId = duplicata (nada é reaplicado).
CREATE TABLE processed_events (
    message_id   UUID        PRIMARY KEY,
    call_id      TEXT        NOT NULL,
    processed_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Estatísticas por ramal, alimentadas só pelos eventos (contadores comutativos: a ordem de entrega não importa).
CREATE TABLE extension_stats (
    number         TEXT        PRIMARY KEY,
    calls_made     INT         NOT NULL DEFAULT 0,
    calls_received INT         NOT NULL DEFAULT 0,
    answered       INT         NOT NULL DEFAULT 0,
    missed         INT         NOT NULL DEFAULT 0,
    rejected       INT         NOT NULL DEFAULT 0,
    talk_seconds   BIGINT      NOT NULL DEFAULT 0,
    last_call_at   TIMESTAMPTZ,
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);
