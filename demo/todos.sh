#!/usr/bin/env bash
# Ensaio completo: roda os cenários em sequência e mostra o placar. Leva uns 10 minutos.
cd "$(dirname "$0")/.." || exit 2
declare -a R
for cen in "f1.sh" "f1.sh midia" "f2.sh" "f3.sh" "f4.sh" "f5.sh" "f5.sh no" "f6.sh" "f7.sh" "f7.sh midia" "f8.sh" "t01.sh" "escala-ramal.sh"; do
  if ./demo/$cen; then R+=("OK     $cen"); else R+=("FALHOU $cen"); fi
done
printf '\n══ Placar ══\n'; printf '   %s\n' "${R[@]}"
printf '%s\n' "${R[@]}" | grep FALHOU >/dev/null && exit 1 || exit 0
