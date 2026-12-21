#!/usr/bin/env bash
# Tear down o11y for one venue, following the Teardown section of terraform/README.md.
#
# Required environment:
#   VENUE                       dev | test | prod
#   CDS_INFRA_DEPLOY_DIR        path to a cds-infra-deploy checkout
#   PROFILE_ADMIN               admin SSO profile
#   PROFILE_PLATFORM_ENGINEER   platform engineer SSO profile
#   PROFILE_POWER_USER          power user SSO profile
# Optional environment:
#   REGION                      AWS region (default: us-west-2)
#
# Usage:
#   teardown.sh [--from-step N] [--include-private-hosted-zone]
#
# Steps 1 and 2 change files and resources outside this script, so it pauses for them.
# Use --from-step to resume after a failure.

set -euo pipefail

REGION="${REGION:-us-west-2}"
FROM_STEP=1
INCLUDE_PHZ=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --from-step)
      FROM_STEP="${2:?--from-step needs a number}"
      shift 2
      ;;
    --include-private-hosted-zone)
      INCLUDE_PHZ=true
      shift
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

for var in VENUE CDS_INFRA_DEPLOY_DIR PROFILE_ADMIN PROFILE_PLATFORM_ENGINEER PROFILE_POWER_USER; do
  if [[ -z "${!var:-}" ]]; then
    echo "Missing required environment variable: ${var}" >&2
    exit 2
  fi
done

case "${VENUE}" in
  dev | test | prod) ;;
  *)
    echo "VENUE must be dev, test, or prod (got: ${VENUE})" >&2
    exit 2
    ;;
esac

export AWS_DEFAULT_REGION="${REGION}"
OPENSEARCH_TG="${CDS_INFRA_DEPLOY_DIR}/venues/${VENUE}/o11y-platform/opensearch/terragrunt.hcl"
UI_DIR="${CDS_INFRA_DEPLOY_DIR}/venues/${VENUE}/o11y-platform/opensearch-ui"

use_profile() {
  eval "$(aws configure export-credentials --profile "$1" --format env)"
  unset AWS_PROFILE
}

destroy() {
  echo ">>> task destroy VENUE=${VENUE} COMPONENT=$1"
  (cd "${CDS_INFRA_DEPLOY_DIR}" && task destroy VENUE="${VENUE}" COMPONENT="$1")
}

pause() {
  read -r -p "$1 Press Enter when done (Ctrl-C to abort): " _
}

step() {
  [[ "${FROM_STEP}" -le "$1" ]]
}

echo "This deletes all indexed data and the UI workspaces for venue '${VENUE}'."
read -r -p "Type the venue name to continue: " CONFIRM
if [[ "${CONFIRM}" != "${VENUE}" ]]; then
  echo "Confirmation did not match; aborting." >&2
  exit 1
fi

if step 1; then
  echo "== Step 1: turn off the CloudFront integration (Platform Engineer)"
  echo "Follow 'Disabling o11y' in the pdc-cds-infra cloudfront/pds-main README for both flags."
  pause "Both flags are disabled and applied."
fi

if step 2; then
  echo "== Step 2: revoke the consumers' OpenSearch access (Power User)"
  while ! grep -Eq '^\s*o11y_cloudfront_batch_enabled\s*=\s*false' "${OPENSEARCH_TG}" \
    || ! grep -Eq '^\s*o11y_cloudfront_streaming_enabled\s*=\s*false' "${OPENSEARCH_TG}"; do
    echo "Set both flags to false in ${OPENSEARCH_TG}:"
    echo "  o11y_cloudfront_batch_enabled     = false"
    echo "  o11y_cloudfront_streaming_enabled = false"
    pause "Edit the file."
  done
  use_profile "${PROFILE_POWER_USER}"
  (cd "${CDS_INFRA_DEPLOY_DIR}" && task plan VENUE="${VENUE}" COMPONENT=o11y-platform/opensearch)
  echo "Expect: consumer role ARNs leave the access policy, two ingress rules are destroyed,"
  echo "and aws_opensearch_domain.this is not replaced."
  read -r -p "Apply this plan? [y/N] " ANSWER
  if [[ "${ANSWER}" != "y" ]]; then
    echo "Aborting before apply." >&2
    exit 1
  fi
  (cd "${CDS_INFRA_DEPLOY_DIR}" && task apply VENUE="${VENUE}" COMPONENT=o11y-platform/opensearch)
fi

if step 3; then
  echo "== Step 3: destroy streaming and Logstash (Platform Engineer)"
  use_profile "${PROFILE_PLATFORM_ENGINEER}"
  destroy o11y-cloudfront-streaming/streaming
  destroy o11y-cloudfront-batch/logstash
fi

if step 4; then
  echo "== Step 4: destroy the batch bucket (Power User)"
  use_profile "${PROFILE_POWER_USER}"
  destroy o11y-cloudfront-batch/s3
fi

if step 5; then
  echo "== Step 5: destroy the IAM roles (Admin)"
  use_profile "${PROFILE_ADMIN}"
  destroy o11y-cloudfront-streaming/iam
  destroy o11y-cloudfront-batch/iam
fi

if step 6; then
  echo "== Step 6: remove the UI application (Power User)"
  use_profile "${PROFILE_POWER_USER}"
  APP_ID="$(cd "${UI_DIR}" && terragrunt output -raw application_id)"
  echo "Application ID: ${APP_ID}"
  (cd "${UI_DIR}" && terragrunt state rm aws_opensearch_application.this)
  aws opensearch delete-application --region "${REGION}" --id "${APP_ID}"

  echo "Waiting for the application to be gone..."
  for _ in $(seq 1 30); do
    if ! STATUS="$(aws opensearch get-application --region "${REGION}" --id "${APP_ID}" \
      --query status --output text 2>&1)"; then
      if [[ "${STATUS}" == *ResourceNotFoundException* ]]; then
        echo "Application deleted."
        break
      fi
      echo "Unexpected error checking the application: ${STATUS}" >&2
      exit 1
    fi
    echo "  status: ${STATUS}"
    sleep 20
  done
fi

if step 7; then
  echo "== Step 7: destroy the domain (Power User)"
  use_profile "${PROFILE_POWER_USER}"
  destroy o11y-platform/opensearch
fi

if step 8 && [[ "${INCLUDE_PHZ}" == "true" ]]; then
  echo "== Step 8: destroy the private hosted zone (Power User)"
  use_profile "${PROFILE_POWER_USER}"
  destroy pdc-cds-infra/private-hosted-zone
elif step 8; then
  echo "== Step 8 skipped: pass --include-private-hosted-zone if no other component in ${VENUE} uses the zone."
fi

echo "Teardown complete for venue '${VENUE}'."
