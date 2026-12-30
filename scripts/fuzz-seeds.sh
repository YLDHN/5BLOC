#!/usr/bin/env bash
# Rejoue les tests Solidity (fuzz + invariants) sur N graines differentes et affiche chaque graine.
# Usage : scripts/fuzz-seeds.sh [N]          (N = 20 par defaut)
# Rejouer un echec : FUZZ_SEED=<graine affichee> npx hardhat test solidity
set -u
N="${1:-20}"
fails=0
for i in $(seq 1 "$N"); do
  seed=$(printf '0x%08x' "$(( (RANDOM << 16) ^ RANDOM ))")
  if FUZZ_SEED="$seed" npx hardhat test solidity > /tmp/paddock-fuzz-last.log 2>&1; then
    printf 'graine %s : OK (%s)\n' "$seed" "$(grep -Eo '[0-9]+ passing' /tmp/paddock-fuzz-last.log)"
  else
    printf 'graine %s : ECHEC\n' "$seed"
    grep -E 'failing|Error' /tmp/paddock-fuzz-last.log | head -5
    fails=$((fails + 1))
  fi
done
echo "Resultat : $((N - fails))/$N graines vertes"
[ "$fails" -eq 0 ]
