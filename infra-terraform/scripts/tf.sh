#!/bin/sh
# Terraform dentro do container do docker compose (serviço "terraform").
#   up            init + apply (com LAN_IP, se definido) + espera o ramal responder. É o que o "docker compose up" roda.
#   <outro>       repassado ao terraform (ex.: plan, output, apply -var 'demo={...}', destroy)
# No fim devolve os arquivos do Terraform ao dono da pasta (o container roda como root).
cd /infra || exit 1
owner=$(stat -c %u:%g /infra)

devolve() { chown "$owner" .terraform.lock.hcl terraform.tfstate terraform.tfstate.backup 2>/dev/null || true; }

if [ "${1:-up}" != up ]; then
  # Um volume novo ainda nao tem providers. Init e idempotente quando ja tem.
  terraform init -input=false -no-color >/tmp/init.log 2>&1 || { cat /tmp/init.log; exit 1; }
  terraform "$@"; rc=$?; devolve; exit $rc
fi

set -e
trap devolve EXIT
echo "== terraform init"
terraform init -input=false -no-color >/tmp/init.log 2>&1 || { cat /tmp/init.log; exit 1; }
if [ -n "${LAN_IP:-}" ]; then
  echo "== terraform apply (modo softphones, lan_ip=$LAN_IP)"
  terraform apply -auto-approve -input=false -no-color -var "lan_ip=$LAN_IP"
else
  echo "== terraform apply"
  terraform apply -auto-approve -input=false -no-color
fi

echo "== esperando os serviços subirem (o ramal responde pelo ALB emulado quando RDS + ECS estão de pé)"
i=0
until wget -q -O /dev/null http://127.0.0.1:4566/_alb/voip-local-ramal/health 2>/dev/null; do
  i=$((i + 1))
  if [ "$i" -ge 90 ]; then echo "ramal ainda não respondeu (veja docker ps / docker logs); siga com ./demo/estado.sh"; exit 0; fi
  sleep 2
done
echo "== pronto: 7 serviços ECS no ar. Confira com ./demo/estado.sh; teste SIP+áudio e F1-F8 no SUBIR.md"
