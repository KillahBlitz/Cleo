#!/usr/bin/env bash
set -euo pipefail
set +x

case "${DEPLOY_NAMESPACE:-}" in
  cleo-dev) manifest_dir=devel; cluster_environment=preproduction; expected_ip=192.168.50.123 ;;
  cleo) manifest_dir=prod; cluster_environment=production; expected_ip=192.168.50.128 ;;
  *) echo 'DEPLOY_NAMESPACE debe ser cleo-dev o cleo.' >&2; exit 1 ;;
esac

export KUBECONFIG="$HOME/.kube/kinasis/$cluster_environment.yaml"
if [[ ! -r "$KUBECONFIG" ]]; then
  echo "El runner no puede leer $KUBECONFIG. Revisa el acceso de kinasis-eye." >&2
  exit 1
fi
kube=(kubectl --kubeconfig "$KUBECONFIG" --context "kinasis-$cluster_environment")
actual_server=$("${kube[@]}" config view --minify -o 'jsonpath={.clusters[0].cluster.server}')
if [[ "$actual_server" != "https://$expected_ip:6443" ]]; then
  echo 'El acceso local no corresponde al clúster esperado.' >&2
  exit 1
fi

umask 077
deploy_tmp=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cleo-deploy.XXXXXX")
export DEPLOY_TMP="$deploy_tmp"
trap 'rm -rf "$deploy_tmp"' EXIT
SOURCE_TREE=$(git rev-parse 'HEAD^{tree}')
SOURCE_COMMIT=$(git rev-parse HEAD)
export SOURCE_TREE SOURCE_COMMIT

if [[ "$manifest_dir" = prod ]]; then
  # Read the exact digests recorded only after a successful devel rollout.
  pre_kube=(kubectl --kubeconfig "$HOME/.kube/kinasis/preproduction.yaml" --context kinasis-preproduction)
  pre_server=$("${pre_kube[@]}" config view --minify -o 'jsonpath={.clusters[0].cluster.server}')
  if [[ "$pre_server" != 'https://192.168.50.123:6443' ]]; then
    echo 'El acceso de preproducción no corresponde al clúster esperado.' >&2
    exit 1
  fi
  if ! "${pre_kube[@]}" --request-timeout=20s -n cleo-dev get configmap cleo-release -o json > "$deploy_tmp/tested-release.json"; then
    echo 'Primero completa un despliegue de devel con este workflow. Producción reutiliza esa versión.' >&2
    exit 1
  fi
  python3 - <<'PYCODE'
import json, os, pathlib, re
root = pathlib.Path(os.environ['DEPLOY_TMP'])
data = json.loads((root / 'tested-release.json').read_text())['data']
if data.get('project') != 'cleo' or data.get('environment') != 'devel' or data.get('sourceTree') != os.environ['SOURCE_TREE']:
    raise SystemExit('main no coincide con la última versión desplegada correctamente en devel. Integra los cambios en devel, espera su despliegue y promueve ese mismo contenido a main.')
lines = []
for key in ['IMAGE']:
    value = data.get(key, '')
    if not re.fullmatch(r'ghcr\.io/[a-z0-9._/-]+@sha256:[a-f0-9]{64}', value):
        raise SystemExit(f'Imagen de devel inválida: {key}.')
    lines.append(f'{key}={value}\n')
(root / 'images.env').write_text(''.join(lines))
print('Reutilizando las imágenes probadas en devel:', data.get('releaseId', ''))
PYCODE
  while IFS='=' read -r image_key image_value; do
    export "$image_key=$image_value"
  done < "$deploy_tmp/images.env"
fi

python3 - <<'PYCODE'
import base64, json, os, pathlib, re
root = pathlib.Path(os.environ['DEPLOY_TMP'])
keys = ['MONGODB_URI', 'NUXT_SESSION_PASSWORD']
images = ['IMAGE']
for key in keys + images + ['RELEASE_ID']:
    if not os.environ.get(key): raise SystemExit(f'Falta {key} en el despliegue.')
if len(os.environ['NUXT_SESSION_PASSWORD']) < 32:
    raise SystemExit('NUXT_SESSION_PASSWORD requiere al menos 32 caracteres.')
if not os.environ['MONGODB_URI'].startswith(('mongodb://', 'mongodb+srv://')):
    raise SystemExit('MONGODB_URI no tiene formato MongoDB.')
for key in images:
    if not re.fullmatch(r'ghcr\.io/[a-z0-9._/-]+@sha256:[a-f0-9]{64}', os.environ[key]):
        raise SystemExit(f'{key} debe ser una imagen GHCR fijada por digest sha256.')
if not re.fullmatch(r'[A-Za-z0-9._-]+', os.environ['RELEASE_ID']):
    raise SystemExit('RELEASE_ID inválido.')
namespace = os.environ['DEPLOY_NAMESPACE']
secret = {'apiVersion': 'v1', 'kind': 'Secret', 'metadata': {'name': 'cleo-runtime', 'namespace': namespace},
          'type': 'Opaque', 'data': {key: base64.b64encode(os.environ[key].encode()).decode() for key in keys}}
(root / 'secrets.json').write_text(json.dumps(secret))
environment = 'devel' if namespace == 'cleo-dev' else 'prod'
manifest = pathlib.Path(f'k8s/{environment}/deployment.yaml').read_text()
for key in images + ['RELEASE_ID']: manifest = manifest.replace('${' + key + '}', os.environ[key])
if '${' in manifest: raise SystemExit('Quedan variables sin sustituir en deployment.yaml.')
(root / 'deployment.yaml').write_text(manifest)
release = {'apiVersion': 'v1', 'kind': 'ConfigMap', 'metadata': {'name': 'cleo-release', 'namespace': namespace},
           'data': {'project': 'cleo', 'environment': environment, 'sourceTree': os.environ['SOURCE_TREE'],
                    'commit': os.environ['SOURCE_COMMIT'], 'releaseId': os.environ['RELEASE_ID'],
                    **{key: os.environ[key] for key in images}}}
(root / 'release.json').write_text(json.dumps(release))
PYCODE

if ! "${kube[@]}" --request-timeout=20s -n "$DEPLOY_NAMESPACE" get secret cleo-tunnel -o name >/dev/null 2>&1; then
  echo 'Falta el Secret cleo-tunnel del entorno o no se puede acceder al clúster.' >&2
  exit 1
fi

if ! "${kube[@]}" --request-timeout=30s -n "$DEPLOY_NAMESPACE" apply --server-side --field-manager=cleo-actions -f "$deploy_tmp/secrets.json" >"$deploy_tmp/secret-output" 2>&1; then
  echo 'No se pudo actualizar cleo-runtime. Revisa conexión y permisos; se omiten credenciales.' >&2
  exit 1
fi
"${kube[@]}" --request-timeout=30s -n "$DEPLOY_NAMESPACE" apply -f "$deploy_tmp/deployment.yaml"

for deployment in cleo; do
  if ! "${kube[@]}" --request-timeout=620s -n "$DEPLOY_NAMESPACE" rollout status "deployment/$deployment" --timeout=600s; then
    "${kube[@]}" --request-timeout=20s -n "$DEPLOY_NAMESPACE" get pods || true
    "${kube[@]}" --request-timeout=20s -n "$DEPLOY_NAMESPACE" get events --sort-by=.metadata.creationTimestamp | tail -25 || true
    echo "Falló el despliegue de $deployment. Revisa imagen, eventos y readiness." >&2
    exit 1
  fi
done
# Publish promotion metadata only after every application deployment is ready.
"${kube[@]}" --request-timeout=30s -n "$DEPLOY_NAMESPACE" apply -f "$deploy_tmp/release.json"
echo "Despliegue completado en $DEPLOY_NAMESPACE: pods de aplicación listos."
