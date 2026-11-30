# Evento `call.completed`, versão 1

O corpo da mensagem contém diretamente o envelope descrito em [call.completed.v1.schema.json](call.completed.v1.schema.json); [call.completed.v1.example.json](call.completed.v1.example.json) traz um exemplo. O schema usa JSON Schema draft 2020-12: o validador deve verificar também os formatos `uuid` e `date-time`. Não são aceitos campos adicionais.

`messageId` identifica a mensagem do contrato e deve ser preservado em republicações; não é o ID do SQS ou SNS. `correlationId` identifica a correlação. `callId` identifica a chamada. Os horários são ISO 8601 com fuso explícito e serão persistidos em UTC. `occurredAt` deve ser igual ou posterior a `endedAt`; `startedAt` deve ser igual ou anterior a `endedAt` e, quando presente, `answeredAt` deve estar entre ambos. Essas comparações entre campos não são expressas pelo JSON Schema e devem ser verificadas pelo consumidor.

A duração é expressa em segundos de conversa, a partir do atendimento. Nesta proposta inicial, `answered` exige `answeredAt`; `missed` e `rejected` omitem esse campo e têm duração zero. A semântica exata e o arredondamento da duração dependem de confirmação com a central, por isso o banco não exige igualdade entre duração e diferença dos horários. Campos opcionais são omitidos, não enviados como `null`. O processamento simulado valida o envelope e as regras temporais antes de gravar os dados.

`callId` tem no máximo 1024 bytes (IDs da Central são ASCII, `call-AAAAMMDD-<uuid>`): é o mesmo limite da consulta `GET /api/v1/calls/{call_id}`, então tudo o que a Auditoria aceita pode ser lido depois.

## Quem publica e quem consome

A Central publica cada evento **uma vez** (outbox) no tópico SNS `chamadas-encerradas`. Cada serviço interessado tem a sua fila assinante, com *raw delivery* (o corpo da mensagem SQS é o envelope, sem o embrulho do SNS) e a sua DLQ:

| Fila | Consumidor | Efeito | Idempotência (R1) |
|---|---|---|---|
| `chamadas-encerradas` | Auditoria (Ruby) | item na tabela `chamadas` | inbox `auditoria-mensagens` na mesma `TransactWriteItems` do item |
| `ramal-chamadas-encerradas` | Ramal (Java) | libera a sessão da chamada (se ainda aberta) e soma estatísticas por ramal | tabela `processed_events` na mesma transação do Postgres |

A entrega é *at-least-once* e sem ordem garantida (SQS Standard): os dois consumidores deduplicam pelo `messageId` e aplicam efeitos que não dependem da ordem. Um `messageId` repetido com outro conteúdo (ou outra chamada) é conflito e vai para a DLQ.
