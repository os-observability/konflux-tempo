#!/bin/bash
set -euo pipefail

# Propagates version information to various static files.
# This file is intentionally kept as a shellscript, to simplify product-specific modifications.


# TODO: update version (major.minor)
RHOSDT_VERSION=3.12
# TODO: set latest supported OCP version, see https://access.redhat.com/support/policy/updates/openshift#dates
MIN_OPENSHIFT_VERSION=4.12


echo "Cloning submodules..."
git submodule update --init --recursive
git -C tempo remote add upstream https://github.com/grafana/tempo.git 2>/dev/null || true
git -C tempo-operator remote add upstream https://github.com/grafana/tempo-operator.git 2>/dev/null || true
git -C api remote add upstream https://github.com/observatorium/api.git 2>/dev/null || true
git -C opa-openshift remote add upstream https://github.com/observatorium/opa-openshift.git 2>/dev/null || true
git -C jaeger remote add upstream https://github.com/jaegertracing/jaeger.git 2>/dev/null || true
git -C jaeger-ui remote add upstream https://github.com/jaegertracing/jaeger-ui.git 2>/dev/null || true

echo "Fetching tags of all submodules..."
git submodule foreach "git fetch --tags upstream"

OPERATOR_VERSION=$(cd tempo-operator && git describe --tags --abbrev=0 | sed 's/^v//')
OPERATOR_TEMPO_VERSION=$(grep -oP '^TEMPO_VERSION \?= \K.*' tempo-operator/Makefile)
TEMPO_VERSION=$(cd tempo && git describe --tags --abbrev=0 | sed 's/^v//')
JAEGER_VERSION=$(cd jaeger && git describe --tags --abbrev=0 | sed 's/^v//')

echo "Fetching versions of released bundles..."
# bundle version format: <rhosdt version>.<z-stream>, e.g. 3.12.1
# multiple streams can be released in parallel (e.g. 3.11.4 and 3.12.5), so look for the latest bundle of this stream
RELEASED_CSVS=$(kubectl get packagemanifests.packages.operators.coreos.com tempo-product -o jsonpath='{.status.channels[*].entries[*].name}')
RELEASED_ZSTREAM=$(tr ' ' '\n' <<< "${RELEASED_CSVS}" | sed -n "s/^tempo-operator\.v${RHOSDT_VERSION//./\\.}\.\([0-9]\+\)$/\1/p" | sort -n | tail -1)
if [[ -n "${RELEASED_ZSTREAM}" ]]; then
  RELEASED_BUNDLE_VERSION=${RHOSDT_VERSION}.${RELEASED_ZSTREAM}
  BUNDLE_ZSTREAM=$((RELEASED_ZSTREAM+1))
else
  # first bundle of a new stream replaces the current channel head
  RELEASED_BUNDLE_VERSION=$(kubectl get packagemanifests.packages.operators.coreos.com tempo-product -o jsonpath='{.status.channels[0].currentCSV}' | sed 's/^.*\.v//')
  BUNDLE_ZSTREAM=1
fi
BUNDLE_VERSION=${RHOSDT_VERSION}.${BUNDLE_ZSTREAM}

echo "Updating version numbers in Dockerfiles and bundle..."
echo
echo "Operator upstream: ${OPERATOR_VERSION}"
echo "Operator Tempo: ${OPERATOR_TEMPO_VERSION}"
echo "Tempo: ${TEMPO_VERSION}"
echo "Jaeger: ${JAEGER_VERSION}"
echo "Bundle: ${BUNDLE_VERSION} (previous: ${RELEASED_BUNDLE_VERSION})"
echo "Min OpenShift version: ${MIN_OPENSHIFT_VERSION}"

# version information in binaries
sed -Ei "s/exportOrFail OPERATOR_VERSION=[^ ]*/exportOrFail OPERATOR_VERSION=\"${BUNDLE_VERSION}\"/g" Dockerfile.operator
sed -Ei "s/exportOrFail VERSION=[^ ]*/exportOrFail VERSION=\"${TEMPO_VERSION}\"/g" Dockerfile.tempo Dockerfile.tempoquery
sed -Ei "s/exportOrFail GIT_LATEST_TAG=[^ ]*/exportOrFail GIT_LATEST_TAG=\"${JAEGER_VERSION}\"/g" Dockerfile.jaegerquery

# container labels
sed -Ei "s/^ARG VERSION=.*/ARG VERSION=${BUNDLE_VERSION}/g" Dockerfile.*
sed -Ei "s/cpe=[^ ]*/cpe=\"cpe:\/a:redhat:openshift_distributed_tracing:${RHOSDT_VERSION}::el9\"/g" Dockerfile.*
sed -Ei "s/com.redhat.openshift.versions=[^ ]*/com.redhat.openshift.versions=v${MIN_OPENSHIFT_VERSION}/g" Dockerfile.bundle

# CSV
yq -i e ".spec.version = \"${BUNDLE_VERSION}\"" bundle-patch/patch_csv.yaml
yq -i e ".metadata.name = \"tempo-operator.v${BUNDLE_VERSION}\"" bundle-patch/patch_csv.yaml
yq -i e ".spec.replaces = \"tempo-operator.v${RELEASED_BUNDLE_VERSION}\"" bundle-patch/patch_csv.yaml
sed -Ei "s/olm.skipRange: '>=(.*) <[^']*/olm.skipRange: '>=\1 <${BUNDLE_VERSION}/g" bundle-patch/patch_csv.yaml

# tekton build pipelines
for event in push pull-request; do
  for f in .tekton/tempo-*-"${event}".yaml; do
    [[ $f == .tekton/tempo-fbc-* ]] && continue

    component=${f##*/}
    component="${component%-${event}.yaml}-${RHOSDT_VERSION//./-}"
    sed -Ei \
      -e "/^ +pipelinesascode\.tekton\.dev\/on-cel-expression:/s/target_branch == \"[^\"]+\"/target_branch == \"rhosdt-${RHOSDT_VERSION}\"/" \
      -e "s|^(    appstudio\.openshift\.io/application: ).*|\1tempo-${RHOSDT_VERSION//./-}|" \
      -e "s|^(    appstudio\.openshift\.io/component: ).*|\1${component}|" \
      -e "s|^(  name: ).*|\1${component}-on-${event}|" \
      -e "s|^(    serviceAccountName: ).*|\1build-pipeline-${component}|" \
      "$f"
  done
done

# integration test pipelines: e2e tests
for f in .tekton/integration-tests/pipelines/tempo-operator-e2e-test-pipeline-*.yaml; do
  yq -i e "(.spec.params[] | select(.name == \"operand_jaeger_query_version\")).default = \"${JAEGER_VERSION}\"" "$f"
  yq -i e "(.spec.params[] | select(.name == \"operator_version\")).default = \"${BUNDLE_VERSION}\"" "$f"
  yq -i e "(.spec.params[] | select(.name == \"operator_tempo_version\")).default = \"${OPERATOR_TEMPO_VERSION}\"" "$f"
  yq -i e "(.spec.params[] | select(.name == \"operator_tempo_query_version\")).default = \"${OPERATOR_TEMPO_VERSION}\"" "$f"
  yq -i e "(.spec.params[] | select(.name == \"operand_tempo_version\")).default = \"${TEMPO_VERSION}\"" "$f"
  yq -i e "(.spec.params[] | select(.name == \"tempo_tests_branch\")).default = \"rhosdt-${RHOSDT_VERSION}\"" "$f"
  yq -i e "(.spec.params[] | select(.name == \"rhosdt_version\")).default = \"${RHOSDT_VERSION}\"" "$f"
done

# integration test pipelines: upgrade tests
for f in .tekton/integration-tests/pipelines/tempo-operator-upgrade-test-fbc-pipeline-*.yaml; do
  yq -i e "(.spec.params[] | select(.name == \"operator_csv_version\")).default = \"tempo-operator.v${BUNDLE_VERSION}\"" "$f"
  yq -i e "(.spec.params[] | select(.name == \"operator_version\")).default = \"${BUNDLE_VERSION}\"" "$f"
  yq -i e "(.spec.params[] | select(.name == \"operator_tempo_version\")).default = \"${OPERATOR_TEMPO_VERSION}\"" "$f"
  yq -i e "(.spec.params[] | select(.name == \"tempo_tests_branch\")).default = \"rhosdt-${RHOSDT_VERSION}\"" "$f"
done
