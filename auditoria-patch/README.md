# Patch da Auditoria: DynamoDB

`dynamodb.patch` leva a Auditoria (Rails) do PostgreSQL para o **DynamoDB**, como no desenho: o consumer da fila `chamadas-encerradas` faz **upsert** na tabela `chamadas`, e a API `/api/v1/calls` lê dela. O código continua o nosso (Rails); só a persistência mudou.

```bash
# na raiz do repositório da Auditoria
git apply caminho/para/dynamodb.patch
docker build -t auditoria:latest .
```

Conferido do zero: `auditoria-voip-main.zip` + o patch gera exatamente o código da pasta `auditoria-voip/`.

## O que muda

| Antes | Depois |
|---|---|
| Postgres (`calls` + `processed_messages`), `db:prepare` ao subir | DynamoDB `chamadas` (chave `call_id`), criada pelo Terraform |
| `Call` / `ProcessedMessage` (ActiveRecord) | `Call` (objeto Ruby) + `CallRepository` |
| transação: chamada + mensagem | upsert em dois passos atômicos e condicionais (abaixo) |
| `/health` consulta o Postgres | `/health` faz `DescribeTable` (`{"status":"ok","dynamodb":"ok"}`) |
| `DATABASE_*` | `DYNAMODB_CALLS_TABLE` (padrão `chamadas`), `DYNAMODB_ENDPOINT` (só MiniStack), `AWS_REGION` |

O upsert mantém as garantias de antes:

1. grava a chamada só se o `call_id` é novo ou já tem exatamente o mesmo conteúdo (impressão digital); senão `Conflict` (vai para a DLQ);
2. registra o `messageId` no mapa `messages` do item só se ele é novo ou tem o mesmo envelope; senão `Conflict`. O valor antigo diz se a mensagem já tinha sido processada (`:duplicate`).

Se o processo cair entre os dois passos, a reentrega refaz o 1 (sem efeito) e completa o 2. **Limitação:** um `messageId` reaproveitado para **outro** `callId` não é mais detectado (antes havia um índice único global).

Testes: 23 specs contra uma tabela temporária num MiniStack (`DYNAMODB_ENDPOINT` precisa apontar para um endpoint local; os specs se recusam a rodar contra a AWS). Os scripts de demonstração (`distributed_demo.rb`, `demo_broker_recovery.sh`) foram adaptados: F2 agora é "processo morto depois do upsert e antes de apagar a mensagem" → a reentrega volta como `duplicate`. Detalhes no README do repositório.
