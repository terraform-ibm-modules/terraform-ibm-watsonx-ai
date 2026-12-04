#!/usr/bin/env bash
# Deletes the watsonx.ai project with the given ID.
# Runs from a destroy time provisioner, so it authenticates with an API key from the
# environment (IBMCLOUD_API_KEY, IC_API_KEY or TF_VAR_ibmcloud_api_key).
# Expected environment: region, project_id.

# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# shellcheck disable=SC2154
if [ -z "${project_id:-}" ]; then
    echo "No project ID recorded, nothing to delete."
    exit 0
fi

# shellcheck disable=SC2154
set_dataplatform_api "$region"
set_token

# shellcheck disable=SC2154
api_call DELETE "${dataplatform_api}/transactional/v2/projects/${project_id}" > /dev/null
echo "Deleted project ${project_id}."
