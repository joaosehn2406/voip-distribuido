# Contexto do sistema

## O sistema em uma frase

Telefonia de ramais (estilo TeamSpeak): softphones **MicroSIP** falam **SIP** com a **Central** (C#), que controla as chamadas. O áudio vai direto entre os ramais (RTP). Cada chamada encerrada vira um evento no **SQS**, consumido pela **Auditoria** (Rails).

```
MicroSIP ◄── SIP/UDP ──► Central (C#) ── outbox ──► SQS (MiniStack) ──► Auditoria (Rails)
   ▲                         │                                              │
   └──── RTP (áudio) ────────┘ Postgres da Central                          └── Postgres da Auditoria
```

Fluxo de uma chamada: (1) o ramal se registra (REGISTER) → (2) o usuário liga (INVITE) → (3) a Central localiza o destino, reserva os dois ramais e toca → (4) o áudio flui por RTP → (5) ao desligar, a Central publica `call.completed`.

## Quem faz o quê

Cada serviço tem o seu próprio repositório.

| Serviço | Linguagem | Repositório | Responsável |
|---|---|---|---|
| Central (SIP, chamadas, outbox) | C# | este | autor da Central |
| Auditoria (consome eventos, guarda histórico e duração) | Ruby on Rails | repositório da Auditoria | autor da Auditoria |
| Serviços novos (a definir pelo grupo) | a definir | a definir | a definir |

## O que a Central entrega aos outros serviços

**Só uma coisa: mensagens no SQS.** Ninguém chama a Central por HTTP.

- Fila: `call-completed` (DLQ: `call-completed-dlq`, `maxReceiveCount` 5, visibilidade 120 s). Criadas por `infra/init-sqs.sh`.
- MiniStack: `http://ministack:4566` (de dentro do compose), região `us-east-1`, credenciais fictícias `test`/`test`.
- Contrato: [`contracts/`](../contracts/README.md), com o JSON Schema do `call.completed` v1.

Resumo do evento (campos exatos no schema):

```json
{
  "messageId": "uuid", "correlationId": "uuid",
  "type": "call.completed", "version": 1, "occurredAt": "2026-11-20T14:05:30Z",
  "payload": {
    "callId": "...", "caller": "1001", "callee": "2001",
    "startedAt": "...", "answeredAt": "... (só se atendida)", "endedAt": "...",
    "durationSeconds": 325, "status": "answered | missed | rejected"
  }
}
```

Regras que valem para quem consome:

1. **A entrega é at-least-once.** A mesma mensagem pode chegar mais de uma vez, sempre com o **mesmo `messageId`**. O consumidor registra o `messageId` processado **na mesma transação** do efeito (tabela `processed_messages`).
2. Duração = segundos de conversa (`endedAt − answeredAt`, arredondado para baixo); 0 se não atendida. `answeredAt` só existe quando `status = answered`.
3. Chamadas que falham antes de tocar (ramal ocupado, erro interno) **não** geram evento.
4. Mensagem inválida: N tentativas e depois DLQ, sem travar as demais.

## O que o enunciado exige de cada serviço

- Banco próprio (ninguém lê o banco de outro serviço).
- `Dockerfile` e endpoint de **health check**.
- Endpoints, credenciais e nomes de fila **só por variável de ambiente**.
- Mensagens no mesmo envelope (`messageId`, `correlationId`, `type`, `version`, `occurredAt`, `payload`), descritas em `contracts/`.
- Subir com `docker compose up`. O enunciado pede o sistema inteiro num único compose; como cada serviço está em um repositório, falta definir onde fica esse compose de integração (ver pendências).
- Consumidor sobrevive à queda do broker e volta a consumir sem reinício (R6).

## Rodando a Central

```powershell
docker compose up --build
```

O compose deste repositório sobe a Central com o que ela precisa (Postgres, MiniStack e a criação das filas).

| O quê | Onde |
|---|---|
| Softphone MicroSIP → SIP | `UDP 5060` (serviço `central-sip`) |
| API HTTP da Central (testes/carga) | `http://localhost:8080` (réplicas até 8090), `8091` (`central-sip`) |
| MiniStack (SQS) | `http://localhost:4566` |

Configurar o MicroSIP: [`README.md`](../README.md). Roteiro de demonstração e cenários de falha: [`DEMO.md`](DEMO.md).

## Quem demonstra o quê (requisitos do enunciado)

| Requisito / cenário | Quem mostra |
|---|---|
| R1 idempotência, F3 mensagem duplicada, F4 mensagem venenosa (DLQ) | **Auditoria** (consumidor) |
| R2/F5 corrida pelo recurso, R3 API assíncrona, R4/F8 réplicas, R5/F1/F7 dependência instável e compensação, F2 serviço morre, R6/F6 broker fora do ar | **Central** |
| 3ª linguagem, 4º serviço, transação com compensação entre serviços | **a definir pelo grupo** |

## Pendências abertas do grupo

- Terceira linguagem e quarto serviço (o enunciado exige no mínimo 3 e 4).
- Registro do tema com o professor.
- Definir onde fica o `docker-compose.yml` de integração que sobe todos os serviços juntos (um repositório extra ou o de um integrante).
- Alinhar com a Auditoria: nome da fila, DLQ e `maxReceiveCount`.
- Decidir se serão publicados eventos de início/atendimento além do `call.completed`.
