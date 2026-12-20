#!/bin/bash
# Build a MultiKueue environment on kind: one manager (hub) and two workers, one for
# training (Job, JobSet) and one for inference (LeaderWorkerSet, Deployment).
#
# Every cluster gets OLM, cert-manager, the JobSet and LWS operators and kueue-operator
# via hack/kind-olm-deploy.sh. The hub reaches each worker through a kubeconfig Secret
# holding a token for a scoped service account on that worker.
#
# Routing is done with two hub ClusterQueues, each with its own MultiKueue AdmissionCheck
# whose MultiKueueConfig lists a single worker:
#
#   LocalQueue training-queue  -> CQ training-cq  -> AC multikueue-training  -> <training worker>
#   LocalQueue inference-queue -> CQ inference-cq -> AC multikueue-inference -> <inference worker>
#
# Environment variables:
#   HUB_CLUSTER        kind cluster name of the manager      (default: mk-hub)
#   TRAINING_CLUSTER   kind cluster name of training worker  (default: mk-training)
#   INFERENCE_CLUSTER  kind cluster name of inference worker (default: mk-inference)
#   DEMO_NAMESPACE     namespace for queues and test workloads (default: multikueue-demo)
#   KUEUE_CR           Kueue CR used on every cluster (default: hack/manifests/kueue-multikueue.yaml)
#   Plus everything hack/kind-olm-deploy.sh accepts (BUNDLE_IMAGE, PULL_SECRET, ...).
#
# Usage:
#   hack/kind-multikueue.sh deploy    # create clusters and install the operator stack (parallel)
#   hack/kind-multikueue.sh connect   # worker identities, hub Secrets, queues, MultiKueue objects
#   hack/kind-multikueue.sh test      # submit Job/JobSet/LWS/Deployment and check placement
#   hack/kind-multikueue.sh all       # deploy + connect + test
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
  cleanup-test) cleanup_test ;;
  all) deploy; connect; run_test ;;
  delete) for c in "${HUB}" "${TRAINING}" "${INFERENCE}"; do kind delete cluster --name "${c}"; done ;;
  *) echo "usage: $0 deploy|connect|test|cleanup-test|all|delete" >&2; exit 1 ;;
esac
