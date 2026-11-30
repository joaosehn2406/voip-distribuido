# Auditoria VoIP

Microsserviço de auditoria de chamadas da disciplina de Sistemas Distribuídos. Aplicação Rails API-only com RSpec: consome o evento `call.completed` da fila SQS `chamadas-encerradas` e faz **upsert** de cada chamada na tabela DynamoDB **`chamadas`**. Não há banco relacional.

```
SQS chamadas-encerradas ──► consumer (rails runner) ──upsert──► DynamoDB chamadas ◄── API /api/v1/calls
```

## Pré-requisitos

No WSL Ubuntu, instale Git e Docker Desktop com integração WSL habilitada, ou Docker Engine com o plugin Docker Compose. Para executar sem containers, instale Ruby 3.3.6 e Bundler; a fila e a tabela continuam vindo do MiniStack.

## Executar com Docker Compose

```bash
cp .env.example .env
docker compose up --build
```

A API estará disponível em `http://localhost:3000`. O Compose inicia o MiniStack, cria a fila (com DLQ) e a tabela (`aws-setup`) e sobe a API e o consumidor independente. O MiniStack deste compose não guarda estado: ao reiniciá-lo, fila e tabela são recriadas vazias pelo `aws-setup`. Para encerrar, use `docker compose down`.

Testes (precisam de um DynamoDB local; cada execução cria e apaga uma tabela temporária):

```bash
docker compose up -d ministack aws-setup
docker compose run --rm -e RAILS_ENV=test api bundle exec rspec
```

Os testes recusam rodar sem `DYNAMODB_ENDPOINT` apontando para um MiniStack local (`localhost`, `127.0.0.1`, `::1` ou `ministack`), para nunca tocar uma tabela real.

## Executar a API no WSL

Com o MiniStack no ar (`docker compose up -d ministack aws-setup`, que publica `127.0.0.1:4566`), exporte as variáveis e suba a API:

```bash
export AWS_REGION=us-east-1 AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test
export DYNAMODB_ENDPOINT=http://localhost:4566 DYNAMODB_CALLS_TABLE=chamadas
bundle install
bundle exec rails server
```

Em outro terminal, com as mesmas variáveis: `RAILS_ENV=test bundle exec rspec`.

## Configuração

| Variável | Quem usa | Padrão |
|---|---|---|
| `DYNAMODB_CALLS_TABLE` | API e consumidor | `chamadas` |
| `DYNAMODB_ENDPOINT` | API e consumidor | vazio = endpoint padrão da AWS (só se define no MiniStack) |
| `AWS_REGION` | todos | obrigatória no consumidor; `us-east-1` na API |
| `SQS_QUEUE_URL`, `SQS_ENDPOINT`, `SQS_VISIBILITY_TIMEOUT` | consumidor | ver abaixo |
| `DEMO_DELAY_SECONDS` | consumidor | só para a demonstração do F2: segundos entre gravar o efeito e confirmar (apagar) a mensagem. Padrão 0 |
| `SECRET_KEY_BASE` | API em `production` | obrigatória |

A aplicação **nunca cria a tabela** em produção: no ECS quem cria é o Terraform (`infra-terraform/`), com chave de partição `call_id` (String) e cobrança por requisição. Para desenvolvimento, `scripts/local_dynamodb.rb setup` cria a tabela no MiniStack.

## Fila SQS local

Com o Compose iniciado, publique o mesmo exemplo duas vezes e consulte o item gravado:

```bash
docker compose run --rm aws-setup bundle exec ruby scripts/local_sqs.rb publish
docker compose run --rm aws-setup bundle exec ruby scripts/local_sqs.rb publish
docker compose logs consumer
curl http://localhost:3000/api/v1/calls/call-20261120-001
docker compose run --rm aws-setup bundle exec ruby scripts/local_dynamodb.rb show call-20261120-001
```

Cada publicação tem um identificador SQS diferente, mas contém o mesmo `messageId` do contrato: o consumidor registra `result=processed` na primeira e `result=duplicate` na segunda, e a tabela fica com uma chamada e um `messageId` (no item e no inbox). Para publicar outro arquivo, acrescente seu caminho no container após `publish`.

O consumidor usa `AWS_REGION`, `SQS_QUEUE_URL` e, opcionalmente, `SQS_ENDPOINT`; sem endpoint, o SDK usa a cadeia padrão de credenciais AWS. No Compose usam-se exclusivamente credenciais fictícias e MiniStack. Os scripts locais exigem `SQS_ENDPOINT` e `DYNAMODB_ENDPOINT` HTTP explícitos em `localhost`, `127.0.0.1`, `::1` ou `ministack`, ignoram credenciais do ambiente e usam `test/test`. Não use o nome `ministack` para um servidor remoto. `SQS_VISIBILITY_TIMEOUT` define a visibilidade em segundos (padrão 120) e `SQS_MAX_RECEIVE_COUNT` o limite de recebimentos antes da DLQ (padrão 5). Execute novamente o setup após alterar a configuração. Ajuste a visibilidade para superar o processamento normal. Mensagens inválidas e conflitos não são excluídos. O consumidor espera até 20 segundos por mensagens, termina o processamento corrente ao receber SIGTERM/SIGINT e somente remove a mensagem depois que o upsert terminou. Erros de recebimento são repetidos com backoff exponencial e jitter, limitado a 30 segundos; uma recepção bem-sucedida reinicia o intervalo.

A documentação do [MiniStack SQS](https://ministack.org/docs/services/sqs) lista suporte a visibilidade e DLQ, e o [código do serviço](https://github.com/ministackorg/ministack/blob/main/ministack/services/sqs.py) implementa long polling e redrive. Para verificar esses recursos na imagem configurada, execute `docker compose run --rm aws-setup bundle exec ruby scripts/check_local_sqs.rb`. O teste cria filas temporárias locais e as remove ao terminar.

## Upsert idempotente no DynamoDB (R1: efeito e messageId na mesma transação)

Duas tabelas: `chamadas` (um item por `call_id`, com os dados da chamada, a impressão digital do conteúdo `call_fingerprint`, `created_at`/`updated_at` e o conjunto `message_ids`) e o inbox `auditoria-mensagens` (um item por `messageId` processado, com a impressão digital do envelope). A gravação é **uma** `TransactWriteItems` (`CallRepository#upsert`), tudo ou nada:

1. `Put` no inbox **se** o `messageId` é novo;
2. `Update` na chamada **se** o `call_id` é novo **ou** já tem a mesma impressão digital, acrescentando o `messageId` a `message_ids`.

Nunca existe o efeito sem o registro do `messageId`, nem o contrário: se o processo cair, a transação inteira não aconteceu e a reentrega a refaz. Se a transação for cancelada pela condição 1, a mensagem já foi processada: mesmo envelope → `:duplicate` (nada é reescrito, nem `updated_at`); envelope diferente → `Conflict`. Condição 2 → outro conteúdo para o mesmo `call_id` → `Conflict`. Conflitos vão para a DLQ. O inbox é global: o mesmo `messageId` usado em **outra** chamada também é detectado. Duas réplicas na mesma mensagem: uma grava, a outra recebe `:duplicate` (com `TransactionConflict` a transação é repetida, até 5 vezes).

`callId` aceito tem até 1024 bytes, o mesmo limite de `GET /api/v1/calls/{call_id}`. Uma mensagem que chega embrulhada numa notificação SNS (assinatura sem *raw delivery*) é desembrulhada antes da validação.

Os horários são gravados como texto ISO 8601 em UTC com 6 casas decimais (`2026-11-20T14:30:00.000000Z`): a ordem do texto é a ordem do tempo, e os filtros de intervalo rodam no próprio DynamoDB.

## Demonstrações distribuídas

Com os serviços locais iniciados e as imagens atualizadas, execute:

```bash
docker compose build
docker compose run --rm --no-deps consumer bundle exec rails runner scripts/distributed_demo.rb
bash scripts/demo_broker_recovery.sh
```

O primeiro comando usa filas temporárias e chamadas com identificadores aleatórios, removidos ao final. Ele verifica F2 (processo encerrado depois do upsert e antes da exclusão da mensagem: o efeito fica gravado e a reentrega é reconhecida como duplicada), F3 (cinco publicações, uma chamada e uma mensagem processada), F4 (mensagem inválida e conflito na DLQ, sem alterar a chamada gravada) e F8 (três processos, 24 entregas e 12 chamadas). Também verifica a recuperação depois de uma falha de conexão com o DynamoDB e depois de uma falha simulada na exclusão SQS. Usa visibilidade de dois segundos e redrive após duas tentativas para acelerar a demonstração; a fila normal mantém os valores configurados. A falha de exclusão e a de conexão com o DynamoDB (endpoint inalcançável) são injetadas apenas no script; as demais operações usam o MiniStack.

O segundo script cria um projeto Compose isolado, para e reinicia seu MiniStack, verifica a falha de recepção e a recuperação automática do consumidor e confirma uma chamada gravada na tabela. Ele remove os containers, a rede e o volume que criou ao terminar. Como o MiniStack desse compose não guarda estado, o script recria a fila e a tabela depois de reiniciar o broker e publica a mensagem em seguida; não demonstra retenção de mensagens durante a queda. A execução requer acesso ao Docker e suporte do Compose à diretiva `!reset`.

## Consulta e saúde

`GET /api/v1/calls` retorna `data` e `pagination` (página, tamanho, total de registros e total de páginas). A ordenação é por início decrescente, com desempate pelo `call_id`. Os filtros opcionais `caller`, `callee` e `status` são correspondências exatas; `started_at_from` e `started_at_to` são limites inclusivos em ISO 8601 com fuso explícito. `page` começa em 1 e `per_page` varia de 1 a 100 (padrão 20). A página máxima é 1000000. Os parâmetros inválidos retornam 400. `GET /api/v1/calls/:call_id` retorna `data` ou 404. Todos os timestamps são UTC.

A listagem é um `Scan` filtrado no DynamoDB; a ordenação e a paginação acontecem na API. Serve para o volume de uma central de ramais. Com milhões de chamadas, o caminho seria um índice secundário por data.

```bash
curl 'http://localhost:3000/api/v1/calls?caller=1001&status=answered&page=1&per_page=10&started_at_from=2026-11-20T00%3A00%3A00Z'
curl http://localhost:3000/health
docker compose exec consumer ruby bin/check_consumer_health.rb
```

`/health` executa um `DescribeTable` na tabela das chamadas e retorna 200 (`{"status":"ok","dynamodb":"ok"}`) ou 503. A verificação separada do consumidor retorna JSON e código de saída 0 somente quando o processo está ativo, o ciclo avançou nos últimos 90 segundos e a última recepção SQS foi bem-sucedida nos últimos 90 segundos; caso contrário retorna código 1. Ela observa a última recepção, não faz uma nova chamada à fila. Processamentos que durem mais de 90 segundos podem ser considerados parados. Execute-a no mesmo container e namespace de processos do consumidor; para múltiplos processos no mesmo container, configure um `CONSUMER_HEALTH_PATH` diferente para cada um e use o mesmo caminho na verificação. O arquivo é temporário e não comprova a identidade do processo após eventual reutilização do PID.

## Contrato

O contrato do evento, suas regras e um exemplo estão em [contracts/](contracts/README.md). O processamento valida o evento por completo antes de gravar.

## Processamento simulado

Sem depender de SQS, processe o exemplo do contrato com a tabela criada:

```bash
docker compose run --rm api bundle exec rails runner 'p CallCompletedProcessor.call(File.read("contracts/call.completed.v1.example.json"))'
```

O serviço retorna `:processed` ao registrar uma mensagem e `:duplicate` em uma reentrega equivalente. Ele lança `CallCompletedProcessor::InvalidMessage` para dados inválidos e `CallCompletedProcessor::Conflict` para identidades reutilizadas com conteúdo incompatível. As impressões digitais normalizam fusos e ordem das propriedades.
