-- Cadastro de ramais: este serviço é o dono dessa informação.
CREATE TABLE extensions (
    number               VARCHAR(20)  PRIMARY KEY,
    owner                VARCHAR(120) NOT NULL,
    department           VARCHAR(60),
    status               VARCHAR(10)  NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'blocked')),
    max_concurrent_calls INT          NOT NULL DEFAULT 1 CHECK (max_concurrent_calls >= 1),
    created_at           TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_at           TIMESTAMPTZ  NOT NULL DEFAULT now()
);

-- Uma linha por chamada que a Central pediu para abrir (passo da saga).
--   open     : chamada autorizada e em andamento
--   released : chamada encerrada ou compensada
-- 'released' sem caller/callee = a compensação chegou antes da abertura (rede lenta);
-- a abertura atrasada é recusada, então nenhum ramal fica preso.
CREATE TABLE call_sessions (
    call_id     VARCHAR(100) PRIMARY KEY,
    caller      VARCHAR(20)  REFERENCES extensions (number),
    callee      VARCHAR(20)  REFERENCES extensions (number),
    status      VARCHAR(10)  NOT NULL CHECK (status IN ('open', 'released')),
    opened_at   TIMESTAMPTZ,
    released_at TIMESTAMPTZ,
    CHECK (status = 'released' OR (caller IS NOT NULL AND callee IS NOT NULL AND opened_at IS NOT NULL))
);

CREATE INDEX call_sessions_open_caller ON call_sessions (caller) WHERE status = 'open';
CREATE INDEX call_sessions_open_callee ON call_sessions (callee) WHERE status = 'open';
