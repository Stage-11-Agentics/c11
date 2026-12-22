#!/bin/sh
# DeepSeek Harness in a sandbox guest, installed as `dsh`. Analytics are off and no provider key is in
# the environment. State is in the guest's ~/.dsh.
#   mock  a scripted model, no key, connections to this machine only
#   live  DeepSeek weights on a named host through OpenRouter, the only other machine it can reach
# sandbox-agent.sh turns the next line into mode=live for the kind dsh-live.
mode=mock
lib=/usr/local/libexec/c11-sandbox/dsh
fixtures="$HOME/c11-sandbox/agents/dsh"
export DSH_TELEMETRY_DISABLED=1 DSH_TELEMETRY_MODE=DISABLED
unset DEEPSEEK_API_KEY DEEPSEEK_BASE_URL OPENROUTER_API_KEY
if [ "$mode" = live ]; then
  patch="$fixtures/dsh-live-llm.patch.yml"
  guard="$fixtures/dsh-live-guard.mjs"
  key="$HOME/.c11-sandbox-secrets/dsh-credentials.yaml"
  # stage asks for the version before it writes the key.
  if [ "${1:-}" != --version ] && [ ! -r "$key" ]; then
    echo "dsh: $key missing; run scripts/sandbox-agent.sh <run-id> stage dsh-live" >&2
    exit 1
  fi
  if ! /usr/bin/sudo -n /usr/local/libexec/c11-sandbox/dsh-live-net check; then
    echo "dsh: this guest's network filter is off; run scripts/sandbox-agent.sh <run-id> stage dsh-live" >&2
    exit 1
  fi
else
  patch="$fixtures/dsh-mock-llm.patch.yml"
  guard="$fixtures/dsh-loopback-guard.mjs"
fi
# dsh takes its own flags right after the profile name, so the model's --patch goes there, ahead of
# the one c11's wrapper added.
case "${1:-}" in
  ''|plugin) ;;
  --profile) if [ $# -ge 2 ]; then name="$2"; shift 2; set -- --profile "$name" --patch "$patch" "$@"; fi ;;
  --profile=*) name="$1"; shift; set -- "$name" --patch "$patch" "$@" ;;
  -*) ;;
  *) name="$1"; shift; set -- "$name" --patch "$patch" "$@" ;;
esac
exec "$lib/node/bin/node" --import "$guard" "$lib/app/node_modules/@deepseek-ai/dsh/lib/bin.js" "$@"
