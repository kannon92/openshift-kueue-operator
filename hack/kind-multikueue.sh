#!/bin/bash
# Build a MultiKueue environment on kind: one manager (hub) and two workers, one for
# training (Job, JobSet) and one for inference (LeaderWorkerSet, Deployment).
#
# Every cluster gets OLM, cert-manager, the JobSet and LWS operators and kueue-operator
# via hack/kind-olm-deploy.sh. The hub reaches each worker through a kubeconfig Secret.
# Two ways to create those Secrets (MK_CONNECT):
#
#   addon   (default) Register the workers with an upstream Open Cluster Management hub
#           (clusteradm) and let the OCM kueue-addon in legacy mode generate them:
#           https://github.com/open-cluster-management-io/addon-contrib/tree/main/kueue-addon
#           The addon creates a ManagedServiceAccount and ClusterPermission per worker,
#           copies the token into a kubeconfig Secret in the Kueue namespace, and turns an
#           OCM Placement (AdmissionCheck controller open-cluster-management.io/placement)
#           into a MultiKueueConfig and MultiKueueClusters.
#   secret  Create a scoped service account on each worker and the hub Secret by hand.
#
# Routing is done with two hub ClusterQueues, each with its own MultiKueue AdmissionCheck
# whose MultiKueueConfig lists a single worker:
#
#   LocalQueue training-queue  -> CQ training-cq  -> AC multikueue-training  -> <training worker>
#   LocalQueue inference-queue -> CQ inference-cq -> AC multikueue-inference -> <inference worker>
#
# In addon mode the MultiKueueConfig is <role>-placement, generated from a Placement that
# selects ManagedClusters labeled workload-type=<role>.
#
# Environment variables:
#   HUB_CLUSTER        kind cluster name of the manager      (default: mk-hub)
#   TRAINING_CLUSTER   kind cluster name of training worker  (default: mk-training)
#   INFERENCE_CLUSTER  kind cluster name of inference worker (default: mk-inference)
#   DEMO_NAMESPACE     namespace for queues and test workloads (default: multikueue-demo)
#   KUEUE_CR           Kueue CR used on every cluster (default: hack/manifests/kueue-multikueue.yaml)
#   MK_CONNECT         addon|secret, how setup connects the clusters (default: addon)
#   HELM               helm binary (default: bin/helm, else helm on PATH)
#   KUEUE_ADDON_VERSION, MSA_VERSION, CLUSTER_PERMISSION_VERSION  OCM chart versions
#   Plus everything hack/kind-olm-deploy.sh accepts (BUNDLE_IMAGE, PULL_SECRET, ...).
#
# Usage:
#   hack/kind-multikueue.sh setup     # deploy, then connect as MK_CONNECT says
#   hack/kind-multikueue.sh all       # setup + test
#   hack/kind-multikueue.sh deploy    # create clusters and install the operator stack (parallel)
#   hack/kind-multikueue.sh ocm       # register the workers with an upstream OCM hub (clusteradm)
#   hack/kind-multikueue.sh connect-addon  # OCM addons + kueue-addon (legacy), placements, queues
#   hack/kind-multikueue.sh connect   # manual worker identities, hub Secrets, queues, MultiKueue
#   hack/kind-multikueue.sh test      # submit Job/JobSet/LWS/Deployment and check placement
#   hack/kind-multikueue.sh cleanup-test  # delete the test workloads
#   hack/kind-multikueue.sh ocm-cleanup   # unregister the workers and remove OCM from every cluster
#   hack/kind-multikueue.sh delete    # delete the three kind clusters
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
HUB=${HUB_CLUSTER:-mk-hub}
TRAINING=${TRAINING_CLUSTER:-mk-training}
INFERENCE=${INFERENCE_CLUSTER:-mk-inference}
NS=${DEMO_NAMESPACE:-multikueue-demo}
KUEUE_NS=openshift-kueue-operator
export KUEUE_CR=${KUEUE_CR:-${REPO_ROOT}/hack/manifests/kueue-multikueue.yaml}
WORKER_SA=multikueue-sa
API=kueue.x-k8s.io/v1beta2

MK_CONNECT=${MK_CONNECT:-addon}
OCM_ADDON_NS=open-cluster-management-addon
KUEUE_ADDON_VERSION=${KUEUE_ADDON_VERSION:-0.1.6}
MSA_VERSION=${MSA_VERSION:-0.12.0}
CLUSTER_PERMISSION_VERSION=${CLUSTER_PERMISSION_VERSION:-0.16.2}
if [[ -z "${HELM:-}" ]]; then
  if [[ -x "${REPO_ROOT}/bin/helm" ]]; then HELM=${REPO_ROOT}/bin/helm; else HELM=helm; fi
fi

log() { echo "==> $*"; }
on() { local c=$1; shift; kubectl --context "kind-${c}" "$@"; }

# role of each worker: cluster|queue suffix
WORKERS=("${TRAINING}|training" "${INFERENCE}|inference")

deploy() {
  local tmp c pids=() rc=0
  tmp=$(mktemp -d)
  for c in "${HUB}" "${TRAINING}" "${INFERENCE}"; do
    log "Deploying ${c} (log: ${tmp}/${c}.log)"
    # A private kubeconfig per run: kind-olm-deploy.sh switches the current context.
    KUBECONFIG="${tmp}/${c}.kubeconfig" KIND_CLUSTER_NAME="${c}" \
      "${REPO_ROOT}/hack/kind-olm-deploy.sh" deploy >"${tmp}/${c}.log" 2>&1 &
    pids+=($!)
    sleep 15
  done
  for pid in "${pids[@]}"; do wait "${pid}" || rc=1; done
  for c in "${HUB}" "${TRAINING}" "${INFERENCE}"; do
    kind export kubeconfig --name "${c}"
    tail -4 "${tmp}/${c}.log"
  done
  [[ ${rc} == 0 ]] || { echo "a deploy failed; see ${tmp}" >&2; exit 1; }
}

queues_yaml() { # <cq> <lq> [admission check]
  cat <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${NS}
  labels:
    kueue.openshift.io/managed: "true"
---
apiVersion: ${API}
kind: ResourceFlavor
metadata:
  name: default-flavor
---
apiVersion: ${API}
kind: ClusterQueue
metadata:
  name: $1
spec:
  namespaceSelector: {}
  resourceGroups:
  - coveredResources: ["cpu", "memory"]
    flavors:
    - name: default-flavor
      resources:
      - name: cpu
        nominalQuota: "4"
      - name: memory
        nominalQuota: 8Gi
EOF
  if [[ -n "${3:-}" ]]; then
    cat <<EOF
  admissionChecksStrategy:
    admissionChecks:
    - name: $3
EOF
  fi
  cat <<EOF
---
apiVersion: ${API}
kind: LocalQueue
metadata:
  name: $2
  namespace: ${NS}
spec:
  clusterQueue: $1
EOF
}

worker_identity_yaml() {
  cat <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${WORKER_SA}
  namespace: ${KUEUE_NS}
---
apiVersion: v1
kind: Secret
type: kubernetes.io/service-account-token
metadata:
  name: ${WORKER_SA}-token
  namespace: ${KUEUE_NS}
  annotations:
    kubernetes.io/service-account.name: ${WORKER_SA}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: multikueue-worker
rules:
EOF
  local gr g r
  for gr in batch/jobs jobset.x-k8s.io/jobsets leaderworkerset.x-k8s.io/leaderworkersets \
            kueue.x-k8s.io/workloads core/pods; do
    g=${gr%%/*}; r=${gr#*/}; [[ ${g} == core ]] && g=""
    cat <<EOF
- apiGroups: ["${g}"]
  resources: ["${r}"]
  verbs: ["create", "delete", "get", "list", "watch", "update", "patch"]
- apiGroups: ["${g}"]
  resources: ["${r}/status"]
  verbs: ["get", "update", "patch"]
EOF
  done
  cat <<EOF
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: multikueue-worker
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: multikueue-worker
subjects:
- kind: ServiceAccount
  name: ${WORKER_SA}
  namespace: ${KUEUE_NS}
EOF
}

# Write a kubeconfig for the worker's service account. The server is the control-plane
# container address on the kind docker network, which the hub's pods can reach.
worker_kubeconfig() { # <cluster> <outfile>
  local c=$1 out=$2 token server ca
  for _ in $(seq 30); do
    token=$(on "${c}" -n "${KUEUE_NS}" get secret "${WORKER_SA}-token" -o jsonpath='{.data.token}' 2>/dev/null || true)
    [[ -n "${token}" ]] && break
    sleep 2
  done
  [[ -n "${token}" ]] || { echo "no token for ${WORKER_SA} on ${c}" >&2; exit 1; }
  server=$(kind get kubeconfig --internal --name "${c}" | yq -r '.clusters[0].cluster.server')
  ca=$(kind get kubeconfig --internal --name "${c}" | yq -r '.clusters[0].cluster."certificate-authority-data"')
  (umask 077; cat >"${out}" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: ${c}
  cluster:
    server: ${server}
    certificate-authority-data: ${ca}
users:
- name: ${WORKER_SA}
  user:
    token: $(echo "${token}" | base64 -d)
contexts:
- name: ${c}
  context:
    cluster: ${c}
    user: ${WORKER_SA}
current-context: ${c}
EOF
  )
}

connect() {
  local w c role tmp
  tmp=$(mktemp -d)
  trap 'rm -rf "${tmp}"' RETURN
  for w in "${WORKERS[@]}"; do
    IFS='|' read -r c role <<<"${w}"
    log "Worker ${c} (${role}): service account, RBAC and queues"
    worker_identity_yaml | on "${c}" apply -f -
    queues_yaml "${role}-cq" "${role}-queue" | on "${c}" apply -f -

    log "Hub Secret ${c}-kubeconfig"
    worker_kubeconfig "${c}" "${tmp}/${c}"
    # The kubeconfig's server is only resolvable on the kind network, so check RBAC by impersonation.
    on "${c}" auth can-i create workloads.kueue.x-k8s.io -n "${NS}" \
      --as="system:serviceaccount:${KUEUE_NS}:${WORKER_SA}" >/dev/null
    on "${HUB}" -n "${KUEUE_NS}" create secret generic "${c}-kubeconfig" \
      --from-file=kubeconfig="${tmp}/${c}" --dry-run=client -o yaml | on "${HUB}" apply -f -

    on "${HUB}" apply -f - <<EOF
apiVersion: ${API}
kind: MultiKueueCluster
metadata:
  name: ${c}
spec:
  clusterSource:
    kubeConfig:
      locationType: Secret
      location: ${c}-kubeconfig
---
apiVersion: ${API}
kind: MultiKueueConfig
metadata:
  name: ${role}-config
spec:
  clusters: ["${c}"]
---
apiVersion: ${API}
kind: AdmissionCheck
metadata:
  name: multikueue-${role}
spec:
  controllerName: kueue.x-k8s.io/multikueue
  parameters:
    apiGroup: kueue.x-k8s.io
    kind: MultiKueueConfig
    name: ${role}-config
EOF
    queues_yaml "${role}-cq" "${role}-queue" "multikueue-${role}" | on "${HUB}" apply -f -
  done

  log "Waiting for MultiKueue to become active"
  on "${HUB}" wait multikueuecluster --all --for=condition=Active --timeout=180s
  on "${HUB}" wait admissioncheck --all --for=condition=Active --timeout=120s
  on "${HUB}" wait clusterqueue --all --for=condition=Active --timeout=120s
  on "${HUB}" get multikueueclusters,admissionchecks,clusterqueues,localqueues -A
}

# --- Open Cluster Management ------------------------------------------------

# A ClusterManager resource alone is not enough: an interrupted init can leave it behind
# without the operator or the hub APIs.
ocm_hub_ready() {
  on "${HUB}" get crd managedclusters.cluster.open-cluster-management.io >/dev/null 2>&1 &&
    on "${HUB}" -n open-cluster-management get deploy cluster-manager >/dev/null 2>&1
}

# Install the upstream OCM cluster manager on the hub and register each worker as a
# ManagedCluster of the same name, so MultiKueueCluster and ManagedCluster names match.
ocm() {
  command -v clusteradm >/dev/null || { echo "clusteradm is required" >&2; exit 1; }
  if ocm_hub_ready; then
    log "OCM cluster manager already installed on ${HUB}"
  else
    log "Installing the OCM cluster manager on ${HUB}"
    # The output contains the join token; do not print it.
    clusteradm init --wait --context "kind-${HUB}" >/dev/null
  fi

  local token hub_api w c role pending=()
  token=$(clusteradm get token --context "kind-${HUB}" --output=json | jq -r '."hub-token"')
  [[ -n "${token}" && "${token}" != null ]] || { echo "could not read the OCM join token" >&2; exit 1; }
  # clusteradm fetches cluster-info from the host, so it needs the host-side URL;
  # --force-internal-endpoint-lookup then gives the agents the kind-network address.
  hub_api=$(kind get kubeconfig --name "${HUB}" | yq -r '.clusters[0].cluster.server')

  for w in "${WORKERS[@]}"; do
    IFS='|' read -r c role <<<"${w}"
    if on "${c}" get klusterlet klusterlet >/dev/null 2>&1; then
      log "${c} already has a klusterlet"
    else
      log "Joining ${c} to the OCM hub"
      clusteradm join --context "kind-${c}" --hub-token "${token}" --hub-apiserver "${hub_api}" \
        --cluster-name "${c}" --force-internal-endpoint-lookup --wait >/dev/null
    fi
    pending+=("${c}")
  done

  log "Accepting ${pending[*]}"
  for c in "${pending[@]}"; do
    timeout 180s bash -c "until kubectl --context kind-${HUB} get managedcluster ${c} >/dev/null 2>&1; do sleep 5; done"
  done
  clusteradm accept --context "kind-${HUB}" --clusters "$(IFS=,; echo "${pending[*]}")" --wait >/dev/null
  on "${HUB}" wait managedcluster "${pending[@]}" --for=condition=ManagedClusterConditionAvailable --timeout=300s

  log "Checking ManifestWork delivery"
  for c in "${pending[@]}"; do
    on "${HUB}" apply -f - >/dev/null <<EOF
apiVersion: work.open-cluster-management.io/v1
kind: ManifestWork
metadata:
  name: ocm-smoke
  namespace: ${c}
spec:
  workload:
    manifests:
    - apiVersion: v1
      kind: ConfigMap
      metadata:
        name: ocm-smoke
        namespace: default
      data:
        cluster: ${c}
EOF
  done
  for c in "${pending[@]}"; do
    on "${HUB}" -n "${c}" wait manifestwork/ocm-smoke --for=condition=Available --timeout=180s
    [[ $(on "${c}" -n default get configmap ocm-smoke -o jsonpath='{.data.cluster}') == "${c}" ]] \
      || { echo "ManifestWork did not reach ${c}" >&2; exit 1; }
    on "${HUB}" -n "${c}" delete manifestwork ocm-smoke --wait --timeout=120s >/dev/null
  done
  on "${HUB}" get managedclusters
}

ocm_cleanup() {
  local w c role
  for w in "${WORKERS[@]}"; do
    IFS='|' read -r c role <<<"${w}"
    if on "${c}" get klusterlet klusterlet >/dev/null 2>&1; then
      log "Unjoining ${c}"
      clusteradm unjoin --context "kind-${c}" --cluster-name "${c}"
    fi
    on "${HUB}" delete managedcluster "${c}" --ignore-not-found --wait --timeout=180s
  done
  if on "${HUB}" get crd clustermanagers.operator.open-cluster-management.io >/dev/null 2>&1; then
    log "Removing the OCM cluster manager from ${HUB}"
    if ! clusteradm clean --context "kind-${HUB}"; then
      # clusteradm clean needs the hub APIs; after an interrupted init only the
      # ClusterManager and its CRD may exist, with no operator left to run its finalizer.
      log "clusteradm clean failed; removing a partial OCM hub install"
      on "${HUB}" patch clustermanager cluster-manager --type=merge \
        -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
      on "${HUB}" delete clustermanager cluster-manager --ignore-not-found --timeout=60s
      on "${HUB}" delete crd clustermanagers.operator.open-cluster-management.io --ignore-not-found
    fi
  fi
  # clusteradm returns while the namespaces still terminate; a new init would then fail.
  for c in "${HUB}" "${TRAINING}" "${INFERENCE}"; do
    log "Waiting for the OCM namespaces on ${c} to go away"
    timeout 300s bash -c "while kubectl --context kind-${c} get ns -o name | grep -q '^namespace/open-cluster-management'; do sleep 5; done"
  done
}

# --- OCM kueue-addon (legacy, kubeconfig Secret) ------------------------------

hub_helm() { "${HELM}" --kube-context "kind-${HUB}" "$@"; }

connect_addon() {
  command -v "${HELM}" >/dev/null || { echo "helm is required (make helm)" >&2; exit 1; }
  ocm_hub_ready || ocm

  log "Installing the managed-serviceaccount, cluster-permission and kueue-addon charts"
  "${HELM}" repo add ocm https://open-cluster-management.io/helm-charts/ --force-update >/dev/null
  "${HELM}" repo update ocm >/dev/null
  hub_helm upgrade --install managed-serviceaccount ocm/managed-serviceaccount \
    --version "${MSA_VERSION}" -n "${OCM_ADDON_NS}" --create-namespace \
    --set featureGates.ephemeralIdentity=true --set enableAddOnDeploymentConfig=true \
    --set hubDeployMode=AddOnTemplate --wait
  # The chart has no default image.
  hub_helm upgrade --install cluster-permission ocm/cluster-permission \
    --version "${CLUSTER_PERMISSION_VERSION}" -n open-cluster-management \
    --set "global.imageOverrides.cluster_permission=quay.io/open-cluster-management/cluster-permission:v${CLUSTER_PERMISSION_VERSION}" \
    --wait
  # Legacy mode (clusterProfile.enabled=false) with a direct connection (no cluster-proxy):
  # MultiKueue uses the ManagedServiceAccount token against each ManagedCluster URL.
  # kueue-operator runs Kueue in its own namespace, not kueue-system.
  hub_helm upgrade --install kueue-addon ocm/kueue-addon \
    --version "${KUEUE_ADDON_VERSION}" -n "${OCM_ADDON_NS}" --create-namespace \
    --set kueue.namespace="${KUEUE_NS}" --wait
  on "${HUB}" -n "${OCM_ADDON_NS}" rollout status deploy/kueue-addon-controller --timeout=300s

  local w c role
  for w in "${WORKERS[@]}"; do
    IFS='|' read -r c role <<<"${w}"
    log "Waiting for the OCM addons on ${c}"
    for addon in managed-serviceaccount multicluster-kueue-manager; do
      timeout 300s bash -c "until kubectl --context kind-${HUB} -n ${c} get managedclusteraddon ${addon} >/dev/null 2>&1; do sleep 5; done"
      on "${HUB}" -n "${c}" wait "managedclusteraddon/${addon}" --for=condition=Available --timeout=300s
    done

    log "Worker ${c} (${role}): label and queues"
    on "${HUB}" label managedcluster "${c}" "workload-type=${role}" --overwrite
    # The addon puts one generic ClusterQueue/LocalQueue on every worker; routing needs a
    # LocalQueue named like the hub one, so create the role-specific queues directly.
    queues_yaml "${role}-cq" "${role}-queue" | on "${c}" apply -f -

    log "Hub: Placement, AdmissionChecks and queues for ${role}"
    on "${HUB}" apply -f - <<EOF
apiVersion: cluster.open-cluster-management.io/v1beta1
kind: Placement
metadata:
  name: ${role}-placement
  namespace: ${KUEUE_NS}
spec:
  clusterSets: ["global"]
  tolerations:
  - key: cluster.open-cluster-management.io/unreachable
    operator: Equal
  - key: cluster.open-cluster-management.io/unavailable
    operator: Equal
  predicates:
  - requiredClusterSelector:
      labelSelector:
        matchLabels:
          workload-type: ${role}
---
# Handled by kueue-addon: writes MultiKueueConfig ${role}-placement from the Placement.
# Not listed on the ClusterQueue.
apiVersion: ${API}
kind: AdmissionCheck
metadata:
  name: ${role}-placement
spec:
  controllerName: open-cluster-management.io/placement
  parameters:
    apiGroup: cluster.open-cluster-management.io
    kind: Placement
    name: ${role}-placement
---
apiVersion: ${API}
kind: AdmissionCheck
metadata:
  name: multikueue-${role}
spec:
  controllerName: kueue.x-k8s.io/multikueue
  parameters:
    apiGroup: kueue.x-k8s.io
    kind: MultiKueueConfig
    name: ${role}-placement
EOF
    queues_yaml "${role}-cq" "${role}-queue" "multikueue-${role}" | on "${HUB}" apply -f -
  done

  log "Waiting for kueue-addon to generate the MultiKueue objects"
  for w in "${WORKERS[@]}"; do
    IFS='|' read -r c role <<<"${w}"
    timeout 300s bash -c "until [ \"\$(kubectl --context kind-${HUB} get multikueueconfig ${role}-placement -o jsonpath='{.spec.clusters}' 2>/dev/null)\" != '' ]; do sleep 5; done" \
      || { echo "MultiKueueConfig ${role}-placement was not generated" >&2; exit 1; }
    on "${HUB}" get multikueueconfig "${role}-placement" -o jsonpath="{.metadata.name}: {.spec.clusters}{'\n'}"
  done
  on "${HUB}" wait multikueuecluster --all --for=condition=Active --timeout=300s
  on "${HUB}" wait admissioncheck --all --for=condition=Active --timeout=180s
  on "${HUB}" wait clusterqueue --all --for=condition=Active --timeout=180s
  on "${HUB}" get multikueueclusters,multikueueconfigs,admissionchecks,clusterqueues
  on "${HUB}" -n "${KUEUE_NS}" get secrets --field-selector type!=kubernetes.io/service-account-token -o name | grep -i -E 'multikueue|mk-' || true
}

setup() {
  deploy
  case "${MK_CONNECT}" in
    addon) ocm; connect_addon ;;
    secret) connect ;;
    *) echo "MK_CONNECT must be addon or secret" >&2; exit 1 ;;
  esac
}

# --- test --------------------------------------------------------------------

POD_SPEC_SNIPPET='      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        seccompProfile:
          type: RuntimeDefault
      containers:
      - name: c
        image: registry.k8s.io/e2e-test-images/agnhost:2.53'
CONTAINER_TAIL='        securityContext:
          allowPrivilegeEscalation: false
          capabilities:
            drop: ["ALL"]
        resources:
          requests:
            cpu: 100m
            memory: 64Mi'

test_workloads() {
  cat <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: train-job
  namespace: ${NS}
  labels:
    kueue.x-k8s.io/queue-name: training-queue
spec:
  parallelism: 2
  completions: 2
  suspend: true
  template:
    spec:
      restartPolicy: Never
${POD_SPEC_SNIPPET}
        args: ["pause"]
        command: ["/agnhost"]
${CONTAINER_TAIL}
---
apiVersion: jobset.x-k8s.io/v1alpha2
kind: JobSet
metadata:
  name: train-jobset
  namespace: ${NS}
  labels:
    kueue.x-k8s.io/queue-name: training-queue
spec:
  suspend: true
  replicatedJobs:
  - name: workers
    replicas: 2
    template:
      spec:
        parallelism: 1
        completions: 1
        template:
          spec:
            restartPolicy: Never
$(echo "${POD_SPEC_SNIPPET}" | sed 's/^/      /')
              args: ["pause"]
              command: ["/agnhost"]
$(echo "${CONTAINER_TAIL}" | sed 's/^/      /')
---
apiVersion: leaderworkerset.x-k8s.io/v1
kind: LeaderWorkerSet
metadata:
  name: infer-lws
  namespace: ${NS}
  labels:
    kueue.x-k8s.io/queue-name: inference-queue
spec:
  replicas: 1
  leaderWorkerTemplate:
    size: 2
    workerTemplate:
      spec:
$(echo "${POD_SPEC_SNIPPET}" | sed 's/^/  /')
          args: ["pause"]
          command: ["/agnhost"]
$(echo "${CONTAINER_TAIL}" | sed 's/^/  /')
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: infer-deploy
  namespace: ${NS}
  labels:
    kueue.x-k8s.io/queue-name: inference-queue
spec:
  replicas: 2
  selector:
    matchLabels:
      app: infer-deploy
  template:
    metadata:
      labels:
        app: infer-deploy
    spec:
${POD_SPEC_SNIPPET}
        args: ["netexec", "--http-port=8080"]
        command: ["/agnhost"]
${CONTAINER_TAIL}
EOF
}

# Prints the clusterName of every Workload in the hub namespace matching a prefix.
placements() { # <owner prefix>
  on "${HUB}" -n "${NS}" get workloads.kueue.x-k8s.io -o json |
    jq -r --arg p "$1" '.items[] | select(.metadata.name | startswith($p)) |
      "\(.metadata.name) admitted=\([.status.conditions[]? | select(.type=="Admitted")][0].status // "-") cluster=\(.status.clusterName // "-")"'
}

expect_on() { # <owner prefix> <cluster>
  local p=$1 want=$2 out
  for _ in $(seq 60); do
    out=$(placements "${p}")
    if [[ -n "${out}" ]] && ! grep -qv "admitted=True cluster=${want}$" <<<"${out}"; then
      echo "PASS ${p}: ${out//$'\n'/; }"
      return 0
    fi
    sleep 5
  done
  echo "FAIL ${p}: expected every workload admitted on ${want}, got: ${out:-none}"
  return 1
}

run_test() {
  local rc=0
  log "Removing test workloads left from an earlier run"
  cleanup_test
  log "Submitting test workloads on the hub"
  test_workloads | on "${HUB}" apply -f -
  expect_on job-train-job "${TRAINING}" || rc=1
  expect_on jobset-train-jobset "${TRAINING}" || rc=1
  expect_on leaderworkerset-infer-lws "${INFERENCE}" || rc=1
  expect_on pod-infer-deploy "${INFERENCE}" || rc=1

  log "Objects on the training worker (${TRAINING})"
  on "${TRAINING}" -n "${NS}" get jobs,jobsets,pods,workloads.kueue.x-k8s.io || true
  log "Objects on the inference worker (${INFERENCE})"
  on "${INFERENCE}" -n "${NS}" get leaderworkersets,pods,workloads.kueue.x-k8s.io || true
  log "No inference objects may land on ${TRAINING}, and no training objects on ${INFERENCE}"
  if on "${TRAINING}" -n "${NS}" get pods -o name | grep -qE 'infer-'; then echo "FAIL inference pods on ${TRAINING}"; rc=1; fi
  if on "${INFERENCE}" -n "${NS}" get pods -o name | grep -qE 'train-'; then echo "FAIL training pods on ${INFERENCE}"; rc=1; fi
  [[ ${rc} == 0 ]] && log "All placement checks passed" || log "Some placement checks failed"
  return ${rc}
}

cleanup_test() {
  test_workloads | on "${HUB}" delete -f - --ignore-not-found --wait --timeout=180s
}

case "${1:-}" in
  deploy) deploy ;;
  connect) connect ;;
  test) run_test ;;
  ocm) ocm ;;
  ocm-cleanup) ocm_cleanup ;;
  connect-addon) connect_addon ;;
  setup) setup ;;
  cleanup-test) cleanup_test ;;
  all) setup; run_test ;;
  delete) for c in "${HUB}" "${TRAINING}" "${INFERENCE}"; do kind delete cluster --name "${c}"; done ;;
  *) echo "usage: $0 setup|all|deploy|ocm|connect-addon|connect|test|cleanup-test|ocm-cleanup|delete" >&2; exit 1 ;;
esac
